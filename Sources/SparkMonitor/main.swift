import SwiftUI
import AppKit
import Combine

// SparkMonitor: macOS menu bar status panel for a remote host. Made for the
// NVIDIA DGX Spark; works against any SSH-reachable Linux box.
//
// When SPARK_PORTS_CMD is unset, the app pipes scanScript (below) over
// `ssh host bash -s`. The script lists listening TCP ports, probes which
// speak HTTP, and emits JSON. Setting SPARK_PORTS_CMD overrides this with
// any remote command that prints the same JSON shape.
//
// Env vars:
//   SPARK_HOST       SSH host or alias. Default: nvidia-dgx-spark.
//   SPARK_PORTS_CMD  Remote command to run instead of the auto-scan.
//   SPARK_HTTP_HOST  Host used when building URLs. Default: same as SPARK_HOST.
//   SPARK_POLL_SECS  Poll interval in seconds. Default: 15.

struct Service: Codable, Identifiable {
    let port: Int
    let service: String
    let group: String
    let notes: String
    let up: Bool
    let cmd: String
    let path: String
    var id: Int { port }
    var openable: Bool { up && !path.isEmpty }
}

let groupOrder: [(key: String, label: String)] = [
    ("ui", "Apps"),
    ("inference", "Models"),
    ("mcp", "MCP"),
    ("orchestration", "Agents"),
    ("tools", "Tools"),
    ("data", "Data"),
    ("service", "Other"),
]

// Scanner piped to the host when SPARK_PORTS_CMD is unset. Mirrors
// scan-ports.sh in the repo root; keep the two in sync.
let scanScript = #"""
PROBE_TIMEOUT="${SPARK_PROBE_TIMEOUT:-1.5}"
json_escape() { printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'; }
rows=$(ss -tlnpH 2>/dev/null | awk '{
  split($4, a, ":"); p = a[length(a)];
  addr = $4; sub(/:[^:]+$/, "", addr);
  net = (addr == "127.0.0.1" || addr == "[::1]") ? 0 : 1;
  c = ""; if (match($0, /users:\(\("[^"]+"/)) c = substr($0, RSTART+9, RLENGTH-10);
  pid = ""; if (match($0, /pid=[0-9]+/)) pid = substr($0, RSTART+4, RLENGTH-4);
  printf "%s|%s|%s|%s\n", p, c, net, pid
}' | awk -F'|' '$1+0 >= 1 && $1+0 < 32768 && !seen[$1]++ &&
    $1 != 22 && $1 != 25 && $1 != 53 && $1 != 631 && $1 != 5353' \
  | sort -t'|' -k1,1n)
[ -z "$rows" ] && { echo '[]'; exit 0; }
tmp=$(mktemp -d)
if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
  docker ps --format '{{.Names}}\t{{.Label "com.docker.compose.project"}}\t{{.Label "com.docker.compose.service"}}\t{{.Label "com.docker.compose.project.working_dir"}}\t{{.Ports}}' 2>/dev/null | \
    awk -F'\t' '{name=$1; proj=$2; svc=$3; wd=$4; ports=$5;
      if (proj == "docker" || proj == "compose") { n=split(wd,parts,"/"); if (n>=2 && parts[n-1]!="") proj=parts[n-1] }
      while(match(ports,/[0-9]+->[0-9]+/)){chunk=substr(ports,RSTART,RLENGTH); ports=substr(ports,RSTART+RLENGTH); split(chunk,a,"->"); split(a[1],b,":"); printf "%s\t%s\t%s\t%s\n",b[length(b)],name,proj,svc}}' > "$tmp/docker_ports"
  docker ps --filter "network=host" --format '{{.Names}}' 2>/dev/null | while read -r cn; do
    cmd=$(docker inspect --format '{{join .Config.Cmd " "}}' "$cn" 2>/dev/null)
    port=$(printf '%s' "$cmd" | grep -oE -- '--port [0-9]+' | grep -oE '[0-9]+$' | head -1)
    [ -n "$port" ] && printf '%s\t%s\t\t\n' "$port" "$cn"
  done >> "$tmp/docker_ports"
fi
fmt_container() {
  local n="$1" proj="$2" svc="$3"; case "$n" in
    mcpo-*) printf 'MCP · %s' "${n#mcpo-}"; return;;
    open-webui) printf 'Open WebUI'; return;; searxng) printf 'SearXNG'; return;;
    *postgres*|*-pg|pg-*) printf 'PostgreSQL'; return;; *mysql*) printf 'MySQL'; return;;
    *redis*) printf 'Redis'; return;; *mongo*) printf 'MongoDB'; return;;
  esac
  if [ -n "$proj" ] && [ -n "$svc" ]; then
    printf '%s · %s' "$(printf '%s' "$proj" | awk '{print toupper(substr($0,1,1)) substr($0,2)}')" "$(printf '%s' "$svc" | tr '_' ' ')"
    return
  fi
  printf '%s' "$n" | sed 's/-[0-9]*$//' | tr '-' ' ' | awk '{for(i=1;i<=NF;i++){$i=toupper(substr($i,1,1)) substr($i,2)}; print}'
}
name_from_cwd() {
  local d; d=$(cat "$tmp/${1}.cwd" 2>/dev/null)
  while [ -n "$d" ] && [ "$d" != "/" ]; do
    local b; b=$(basename "$d"); d=$(dirname "$d")
    case "$b" in ''|.|src|dist|lib|app|server|backend|frontend|services|ui|bin|build|workspaces) ;;
      *) printf '%s' "$b" && return;; esac
  done
}
name_from_cmdline() {
  local cl; cl=$(cat "$tmp/${1}.cmdline" 2>/dev/null) || return; [ -z "$cl" ] && return
  printf '%s' "$cl" | grep -q 'vllm serve' && {
    local m; m=$(printf '%s' "$cl" | grep -oE -- '--served-model-name [^ ]+' | awk '{print $2; exit}')
    [ -n "$m" ] && printf 'vLLM · %s' "$m" || printf 'vLLM'; return; }
  printf '%s' "$cl" | grep -q 'litellm' && printf 'LiteLLM' && return
  printf '%s' "$cl" | grep -q 'jupyter'  && printf 'Jupyter'  && return
  if printf '%s' "$cl" | grep -qE '(^| )(node|/usr/bin/node) '; then
    local script; script=$(printf '%s' "$cl" | tr ' ' '\n' | grep -E '\.(mjs|cjs|js|ts)$' | grep -v node_modules | head -1)
    if [ -n "$script" ]; then
      local dir; dir=$(basename "$(dirname "$script")")
      case "$dir" in .|bin|src|dist|lib|app|scripts) ;; *) printf '%s' "$dir" && return;; esac
    fi
    name_from_cwd "$1"; return
  fi
  if printf '%s' "$cl" | grep -qE '^[^ ]*(python[0-9.]*|uvicorn|gunicorn) '; then
    local a eb
    for a in $cl; do
      case "$a" in -*|[0-9]*|*:*) continue;; esac
      eb=$(basename "$a")
      case "$eb" in
        python*|uvicorn|gunicorn|app|main|run|server) continue;;
        *.py) eb="${eb%.py}"; case "$eb" in app|main|run|server) continue;; esac
              printf '%s' "$eb"; return;;
        *) printf '%s' "$eb"; return;;
      esac
    done
    name_from_cwd "$1"; return
  fi
}
while IFS='|' read -r port cmd net pid; do
  printf '%s' "$net" > "$tmp/${port}.net"
  if [ -n "$pid" ]; then
    tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null > "$tmp/${port}.cmdline"
    readlink "/proc/$pid/cwd" 2>/dev/null > "$tmp/${port}.cwd"
  fi
done <<< "$rows"
while IFS='|' read -r port cmd net pid; do
  ( curl -s -m "$PROBE_TIMEOUT" "http://127.0.0.1:$port/" 2>/dev/null \
      | head -c 16384 > "$tmp/${port}.body"
    if [ -s "$tmp/${port}.body" ]; then printf '1' > "$tmp/${port}.http"; else rm -f "$tmp/${port}.body"; fi
    if [ -f "$tmp/${port}.http" ]; then
      models=$(curl -s -m 1 "http://127.0.0.1:$port/v1/models" 2>/dev/null)
      printf '%s' "$models" | grep -q '"object"[[:space:]]*:[[:space:]]*"list"' && printf '%s' "$models" > "$tmp/${port}.vllm"
      tags=$(curl -s -m 1 "http://127.0.0.1:$port/api/tags" 2>/dev/null)
      printf '%s' "$tags" | grep -q '"models"' && printf '%s' "$tags" > "$tmp/${port}.ollama"
    fi ) &
done <<< "$rows"
wait
extract_title() { sed -n 's/.*<title[^>]*>\([^<]*\)<\/title>.*/\1/Ip' "$1" 2>/dev/null | head -1 | sed 's/^[[:space:]]*//;s/[[:space:]]*$//'; }
match_title() {
  local t="$1"; case "$t" in
    *"Open WebUI"*) echo "Open WebUI|ui|/";; *"AnythingLLM"*) echo "AnythingLLM|ui|/";;
    *"Lobe Chat"*) echo "Lobe Chat|ui|/";; *"Jan"*) echo "Jan|ui|/";;
    *"text-generation-webui"*) echo "oobabooga|ui|/";; *"LiteLLM"*) echo "LiteLLM|inference|/";;
    *"LocalAI"*) echo "LocalAI|inference|/";; *"Stable Diffusion"*) echo "Stable Diffusion|ui|/";;
    *"ComfyUI"*) echo "ComfyUI|ui|/";; *"InvokeAI"*) echo "InvokeAI|ui|/";;
    *"Flowise"*) echo "Flowise|orchestration|/";; *"LangFlow"*) echo "LangFlow|orchestration|/";;
    *"n8n"*) echo "n8n|orchestration|/";; *"Dify"*) echo "Dify|orchestration|/";;
    *"JupyterLab"*) echo "JupyterLab|data|/";; *"Jupyter"*) echo "Jupyter|data|/";;
    *"Grafana"*) echo "Grafana|data|/";; *"Prometheus"*) echo "Prometheus|data|/";;
    *"Netdata"*) echo "Netdata|data|/";; *"pgAdmin"*) echo "pgAdmin|data|/";;
    *"Metabase"*) echo "Metabase|data|/";; *"code-server"*) echo "code-server|tools|/";;
    *"Gitea"*) echo "Gitea|tools|/";; *"Portainer"*) echo "Portainer|tools|/";;
    *"Traefik"*) echo "Traefik|tools|/";; *"SearXNG"*) echo "SearXNG|tools|/";;
    *"Whoogle"*) echo "Whoogle|tools|/";; *) echo "";;
  esac
}
classify_group() {
  local port="$1" cmd="$2" http="$3"
  case "$port" in 5432|3306|6379|27017|5984|9200) echo data; return;; esac
  case "$cmd" in postgres|mysqld|redis*|mongod) echo data; return;; ollama) echo inference; return;; esac
  case "$(cat "$tmp/${port}.cmdline" 2>/dev/null)" in *openhands*|*agent-server*) echo orchestration; return;; esac
  [ "$http" = 1 ] && { echo ui; return; }; echo service
}
printf '['; first=1
while IFS='|' read -r port cmd net pid; do
  [ -z "$port" ] && continue
  http=0; [ -f "$tmp/${port}.http" ] && http=1
  network=1; [ -f "$tmp/${port}.net" ] && network=$(cat "$tmp/${port}.net")
  name=""; group=""; path=""; notes_override=""
  if [ -f "$tmp/docker_ports" ]; then
    dline=$(awk -F'\t' -v p="$port" '$1==p{print; exit}' "$tmp/docker_ports")
    dname=$(printf '%s' "$dline" | cut -f2)
    if [ -n "$dname" ]; then
      formatted=$(fmt_container "$dname" "$(printf '%s' "$dline" | cut -f3)" "$(printf '%s' "$dline" | cut -f4)")
      if [ -n "$formatted" ]; then
        name="$formatted"
        case "$dname" in mcpo-*) group="mcp";; open-webui|*webui*) group="ui";; searxng|whoogle) group="tools";; *postgres*|*pg*|*mysql*|*redis*|*mongo*) group="data";; *) ;; esac
      fi
    fi
  fi
  if [ "$http" = 1 ]; then
    if [ -f "$tmp/${port}.vllm" ]; then
      model_id=$(grep -o '"id":"[^"]*"' "$tmp/${port}.vllm" 2>/dev/null | head -1 | cut -d'"' -f4)
      name="${model_id:+vLLM · $model_id}"; name="${name:-vLLM}"; group="inference"; path=""
    elif [ -f "$tmp/${port}.ollama" ]; then
      model_names=$(grep -o '"name":"[^"]*"' "$tmp/${port}.ollama" 2>/dev/null | cut -d'"' -f4 | head -3 | paste -sd ',' - 2>/dev/null)
      name="Ollama"; group="inference"; path=""
      [ -n "$model_names" ] && notes_override="$model_names"
    elif [ -z "$name" ] && [ -f "$tmp/${port}.body" ]; then
      title=$(extract_title "$tmp/${port}.body")
      if [ -n "$title" ]; then
        sig=$(match_title "$title")
        if [ -n "$sig" ]; then
          name=$(printf '%s' "$sig" | cut -d'|' -f1); group=$(printf '%s' "$sig" | cut -d'|' -f2); path=$(printf '%s' "$sig" | cut -d'|' -f3)
        else
          name="$title"; group="ui"; path="/"
        fi
        if grep -qxF "$name" "$tmp/titles_seen" 2>/dev/null; then
          cl_name=$(name_from_cmdline "$port"); [ -n "$cl_name" ] && name="$cl_name"
        else
          printf '%s\n' "$name" >> "$tmp/titles_seen"
        fi
      fi
    fi
    if ! [ -f "$tmp/${port}.vllm" ] && ! [ -f "$tmp/${port}.ollama" ]; then path="/"; fi
    [ "$network" = 0 ] && path=""
  fi
  if [ -z "$name" ]; then cl_name=$(name_from_cmdline "$port"); [ -n "$cl_name" ] && name="$cl_name"; fi
  if [ -z "$name" ]; then case "$port" in 3350) name="xrdp · sesman";; 3389) name="xrdp · RDP";; 5900|5901) name="VNC";; esac; fi
  [ -z "$name" ] && name="${cmd:-port $port}"
  [ -z "$group" ] && group=$(classify_group "$port" "$cmd" "$http")
  if [ -n "$notes_override" ]; then notes="$notes_override"
  else notes=""; [ -n "$cmd" ] && notes="process: $cmd"; fi
  [ $first -eq 1 ] && first=0 || printf ','
  printf '{"port":%s,"service":"%s","group":"%s","notes":"%s","up":true,"cmd":"%s","path":"%s"}' \
    "$port" "$(json_escape "$name")" "$group" "$(json_escape "$notes")" "$(json_escape "$cmd")" "$path"
done <<< "$rows"
printf ']\n'
rm -rf "$tmp"
"""#

// Fetches GPU stats, token counts, and discovered model info in one SSH round-trip.
// Enumerates all vllm-*.service units, reads their start scripts for model metadata,
// and queries /v1/models on running instances for confirmation.
let statsScript = #"""
gpu=$(curl -s -m 2 http://127.0.0.1:3737/api/gpu 2>/dev/null); [ -z "$gpu" ] && gpu='{}'
stats=$(curl -s -m 2 http://127.0.0.1:3737/api/stats 2>/dev/null); [ -z "$stats" ] && stats='{}'
daily=$(curl -s -m 2 http://127.0.0.1:3737/api/daily 2>/dev/null); [ -z "$daily" ] && daily='{"rows":[]}'
je() { printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'; }
models_json='['
first=1
while IFS= read -r svc; do
  [ -z "$svc" ] && continue
  id="${svc%.service}"
  active=$(systemctl --user is-active "$svc" 2>/dev/null); [ -z "$active" ] && active=inactive
  script=$(systemctl --user cat "$svc" 2>/dev/null | grep 'ExecStart=' | sed 's/.*ExecStart=//')
  hf_model=''; served=''; port=0; kind=inference; desc=''
  if [ -n "$script" ] && [ -f "$script" ]; then
    hf_model=$(grep -oE '^exec vllm serve [^ ]+' "$script" | awk '{print $4}')
    served=$(grep -oE -- '--served-model-name [^ ]+' "$script" | awk '{print $2; exit}')
    port=$(grep -oE -- '--port [0-9]+' "$script" | awk '{print $2; exit}')
    grep -qiE 'embed|Embedding' "$script" && kind=embed
    grep -qiE 'rerank|bge-reranker' "$script" && kind=rerank
  fi
  desc=$(systemctl --user cat "$svc" 2>/dev/null | grep '^Description=' | sed 's/^Description=//')
  [ -z "$port" ] && port=0
  [ -z "$served" ] && served="$id"
  [ $first -eq 1 ] && first=0 || models_json="${models_json},"
  models_json="${models_json}{\"serviceId\":\"$(je "$id")\",\"hfModel\":\"$(je "$hf_model")\",\"servedName\":\"$(je "$served")\",\"description\":\"$(je "$desc")\",\"port\":$port,\"active\":$([ "$active" = "active" ] && echo true || echo false),\"kind\":\"$(je "$kind")\"}"
done < <(systemctl --user list-unit-files 'vllm-*.service' --no-legend --no-pager 2>/dev/null | awk '{print $1}')
# Also detect inference model containers (Docker)
if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
  while IFS='|' read -r cname cstate; do
    [ -z "$cname" ] && continue
    case "$cname" in
      *qwen*|*gemma*|*embed*|*rerank*|*sglang*|*vllm*) ;;
      *) continue;;
    esac
    cport=0; chf_model=''; cserved=''
    cmdline=$(docker inspect "$cname" --format '{{join .Config.Cmd " "}}' 2>/dev/null)
    [ -z "$cmdline" ] && continue
    cport=$(printf '%s' "$cmdline" | grep -oP '(?<=--port )[0-9]+')
    [[ "$cport" =~ ^[0-9]+$ ]] || cport=0
    chf_model=$(printf '%s' "$cmdline" | grep -oP '(?<=--model-path )\\S+')
    cserved=$(printf '%s' "$cmdline" | grep -oP '(?<=--served-model-name )\\S+')
    [ -z "$cserved" ] && cserved="$cname"
    ckind=inference
    printf '%s' "$cmdline" | grep -qiE 'embed|Embedding' && ckind=embed
    printf '%s' "$cmdline" | grep -qiE 'rerank|bge-reranker' && ckind=rerank
    [ $first -eq 1 ] && first=0 || models_json="${models_json},"
    models_json="${models_json}{\"serviceId\":\"$(je "$cname")\",\"hfModel\":\"$(je "$chf_model")\",\"servedName\":\"$(je "$cserved")\",\"description\":\"$(je "docker: $cname")\",\"port\":$cport,\"active\":$([ "$cstate" = "running" ] && echo true || echo false),\"kind\":\"$(je "$ckind")\",\"runtime\":\"docker\"}"
  done < <(docker ps -a --format '{{.Names}}|{{.State}}' 2>/dev/null | grep -iE 'qwen|gemma|embed|rerank|sglang|vllm')
fi
models_json="${models_json}]"
litellm_s=$(systemctl --user is-active litellm.service 2>/dev/null); [ -z "$litellm_s" ] && litellm_s=inactive
printf '{"gpu":%s,"stats":%s,"daily":%s,"models":%s,"litellm":"%s"}' \
  "$gpu" "$stats" "$daily" "$models_json" "$litellm_s"
"""#

// MARK: - Theme

enum Theme {
    static let green  = Color(red: 118/255, green: 185/255, blue: 0)
    static let red    = Color(red: 0.886, green: 0.333, blue: 0.310)
    static let amber  = Color(red: 1.0,  green: 0.72, blue: 0.20)
    static let panel  = Color(red: 0.086, green: 0.086, blue: 0.094)
    static let surface       = Color(white: 1, opacity: 0.04)
    static let surfaceStrong = Color(white: 1, opacity: 0.07)
    static let rowHover  = Color.white.opacity(0.06)
    static let divider   = Color.white.opacity(0.08)
    static let textPrimary = Color(white: 0.92)
    static let textMuted   = Color(white: 0.48)
    static let portBadge   = Color.white.opacity(0.07)
}

func groupColor(_ group: String) -> Color {
    switch group {
    case "ui":            return Color(red: 0.38, green: 0.68, blue: 1.0)
    case "inference":     return Color(red: 0.46, green: 0.73, blue: 0.0)
    case "mcp":           return Color(red: 0.80, green: 0.55, blue: 1.0)
    case "orchestration": return Color(red: 1.0,  green: 0.72, blue: 0.30)
    case "tools":         return Color(red: 0.60, green: 0.85, blue: 0.75)
    case "data":          return Color(red: 0.55, green: 0.75, blue: 1.0)
    default:              return Theme.textMuted
    }
}

func iconName(for svc: Service) -> String {
    let n = svc.service.lowercased()
    if n.contains("webui") || n.contains("open webui") { return "bubble.left.and.bubble.right" }
    if n.contains("dashboard") { return "gauge.with.dots.needle.50percent" }
    if n.contains("token") { return "chart.line.uptrend.xyaxis" }
    if n.contains("chatwoot") { return "message" }
    if n.contains("dify") { return "square.stack.3d.up" }
    if n.contains("solomon") { return "brain" }
    if n.contains("openhands") || n.contains("agent") { return "point.3.connected.trianglepath.dotted" }
    if n.contains("litellm") { return "arrow.triangle.branch" }
    if n.contains("vllm") { return "cpu" }
    if n.contains("embed") { return "link" }
    if n.contains("rerank") { return "arrow.up.arrow.down" }
    if n.contains("mcp") { return "puzzlepiece.extension" }
    if n.contains("searxng") || n.contains("whoogle") { return "magnifyingglass" }
    if n.contains("jupyter") { return "diamond" }
    if n.contains("grafana") { return "chart.bar.fill" }
    if n.contains("prometheus") { return "flame" }
    if n.contains("postgres") || n.contains("pgadmin") { return "cylinder.split.1x2" }
    if n.contains("redis") { return "memorychip" }
    if n.contains("nginx") { return "network" }
    if n.contains("comfyui") || n.contains("stable diffusion") { return "photo.artframe" }
    if n.contains("code-server") { return "chevron.left.forwardslash.chevron.right" }
    if n.contains("portainer") { return "shippingbox" }
    if n.contains("gitea") { return "arrow.triangle.pull" }
    if n.contains("n8n") || n.contains("flowise") || n.contains("langflow") { return "point.3.connected.trianglepath.dotted" }
    if n.contains("xrdp") || n.contains("rdp") { return "display" }
    switch svc.group {
    case "ui":            return "macwindow"
    case "inference":     return "cpu"
    case "mcp":           return "puzzlepiece.extension"
    case "orchestration": return "point.3.connected.trianglepath.dotted"
    case "tools":         return "wrench.and.screwdriver"
    case "data":          return "internaldrive"
    default:              return "circle"
    }
}

// MARK: - Dashboard Data

struct GPUInfo: Codable {
    let ok: Bool?
    let name: String?
    let util: Double?
    let temp: Double?
    let power: Double?
    let clockMhz: Double?
    let memUsedGB: Double?
    let memTotalGB: Double?
}

struct TokenStats: Codable {
    let totalGen: Int?
    let totalRequests: Int?
    let cacheHitRate: Int?
}

struct DailyRow: Codable {
    let date: String
    let generation: Int?
    let requests: Int?
}

struct DailyData: Codable {
    let rows: [DailyRow]?
}

struct DashStats: Codable {
    let gpu: GPUInfo?
    let stats: TokenStats?
    let daily: DailyData?
    let models: [ModelEntry]?
    let litellm: String?
}

struct ModelEntry: Codable, Identifiable {
    let serviceId: String
    let hfModel: String
    let servedName: String
    let description: String
    let port: Int
    let active: Bool
    let kind: String
    let runtime: String?
    var id: String { serviceId }

    // Strip quantization suffixes for a clean display name.
    var shortName: String {
        var base = hfModel.split(separator: "/").last.map(String.init) ?? servedName
        for suffix in ["-NVFP4", "-FP8-dynamic", "-FP8", "-dynamic", "-A4B", "-A3B"] {
            base = base.replacingOccurrences(of: suffix, with: "")
        }
        return base.isEmpty ? servedName : base
    }

    var symbol: String {
        switch kind {
        case "embed":  return "link"
        case "rerank": return "arrow.up.arrow.down"
        default:       return "cpu"
        }
    }

    var kindLabel: String {
        switch kind {
        case "embed":  return "Embedding"
        case "rerank": return "Reranker"
        default:       return "Inference"
        }
    }

    var subtitle: String { "\(kindLabel) · port \(port)" }
}

// MARK: - Helpers

func fmtTokens(_ n: Int) -> String {
    if n >= 1_000_000 { return String(format: "%.2fM", Double(n) / 1_000_000) }
    if n >= 1_000     { return String(format: "%.1fK", Double(n) / 1_000) }
    return "\(n)"
}

func todayDateStr() -> String {
    let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"
    return f.string(from: Date())
}

// MARK: - Store

final class Store: ObservableObject {
    @Published var services: [Service] = []
    @Published var dashboardData: DashStats?
    @Published var modelStates: [String: Bool] = [:]
    @Published var reachable = false
    @Published var fetching = false
    @Published var fetchingStats = false
    @Published var lastUpdate: Date?
    @Published var offlineSince: Date?

    let sshHost  = ProcessInfo.processInfo.environment["SPARK_HOST"]      ?? "nvidia-dgx-spark"
    let httpHost = ProcessInfo.processInfo.environment["SPARK_HTTP_HOST"]
        ?? ProcessInfo.processInfo.environment["SPARK_HOST"] ?? "nvidia-dgx-spark"
    let overrideCmd = ProcessInfo.processInfo.environment["SPARK_PORTS_CMD"]

    // MARK: Services scan

    func refresh() {
        guard !fetching else { return }
        fetching = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            let (ok, list) = self.fetchServices()
            DispatchQueue.main.async {
                self.fetching = false
                self.reachable = ok
                if ok {
                    self.services = list
                    self.lastUpdate = Date()
                    self.offlineSince = nil
                } else if self.offlineSince == nil {
                    self.offlineSince = Date()
                }
            }
        }
    }

    private func fetchServices() -> (Bool, [Service]) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        let base = ["-o", "ConnectTimeout=4", "-o", "BatchMode=yes", sshHost]
        let autoScan = (overrideCmd == nil)
        proc.arguments = base + [autoScan ? "bash -s" : overrideCmd!]
        let outPipe = Pipe(); proc.standardOutput = outPipe
        proc.standardError = Pipe()
        let inPipe = Pipe(); if autoScan { proc.standardInput = inPipe }
        do { try proc.run() } catch { return (false, []) }
        if autoScan {
            inPipe.fileHandleForWriting.write(Data(scanScript.utf8))
            inPipe.fileHandleForWriting.closeFile()
        }
        let data = outPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0,
              let list = try? JSONDecoder().decode([Service].self, from: data) else {
            return (false, [])
        }
        return (true, macProbe(host: httpHost, services: list))
    }

    // MARK: Dashboard stats

    func refreshStats() {
        guard !fetchingStats else { return }
        fetchingStats = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            let result = self.fetchDashboard()
            DispatchQueue.main.async {
                self.fetchingStats = false
                if let result {
                    self.dashboardData = result
                    for m in result.models ?? [] { self.modelStates[m.serviceId] = m.active }
                    if let ls = result.litellm { self.modelStates["litellm"] = (ls == "active") }
                }
            }
        }
    }

    private func fetchDashboard() -> DashStats? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        proc.arguments = ["-o", "ConnectTimeout=4", "-o", "BatchMode=yes", sshHost, "bash -s"]
        let outPipe = Pipe(); proc.standardOutput = outPipe
        proc.standardError = Pipe()
        let inPipe = Pipe(); proc.standardInput = inPipe
        do { try proc.run() } catch { return nil }
        inPipe.fileHandleForWriting.write(Data(statsScript.utf8))
        inPipe.fileHandleForWriting.closeFile()
        let data = outPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else { return nil }
        return try? JSONDecoder().decode(DashStats.self, from: data)
    }

    // MARK: Model toggle

    func toggleModel(_ serviceId: String, on: Bool) {
        modelStates[serviceId] = on
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let model = (self.dashboardData?.models ?? []).first { $0.serviceId == serviceId }
            let cmd: String
            if model?.runtime == "docker" {
                let action = on ? "start" : "stop"
                cmd = "docker \(action) \(serviceId)"
            } else {
                let action = on ? "start" : "stop"
                cmd = "systemctl --user \(action) \(serviceId).service"
            }
            _ = self.runSSHCmd(cmd)
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.refreshStats() }
        }
    }

    private func runSSHCmd(_ command: String) -> Bool {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        proc.arguments = ["-o", "ConnectTimeout=4", "-o", "BatchMode=yes", sshHost, command]
        proc.standardOutput = Pipe(); proc.standardError = Pipe()
        do { try proc.run() } catch { return false }
        proc.waitUntilExit()
        return proc.terminationStatus == 0
    }

    // MARK: Utilities

    private func macProbe(host: String, services: [Service]) -> [Service] {
        let candidates = services.filter { !$0.path.isEmpty }
        guard !candidates.isEmpty else { return services }
        var reachable = Set<Int>()
        let lock = NSLock()
        let group = DispatchGroup()
        let session = URLSession(configuration: {
            let c = URLSessionConfiguration.ephemeral
            c.timeoutIntervalForRequest = 2
            c.timeoutIntervalForResource = 2
            return c
        }())
        for svc in candidates {
            guard let url = URL(string: "http://\(host):\(svc.port)/") else { continue }
            group.enter()
            var req = URLRequest(url: url); req.httpMethod = "HEAD"
            session.dataTask(with: req) { _, resp, _ in
                if resp != nil { lock.lock(); reachable.insert(svc.port); lock.unlock() }
                group.leave()
            }.resume()
        }
        group.wait(); session.invalidateAndCancel()
        return services.map { svc in
            guard !svc.path.isEmpty, !reachable.contains(svc.port) else { return svc }
            return Service(port: svc.port, service: svc.service, group: svc.group,
                           notes: svc.notes, up: svc.up, cmd: svc.cmd, path: "")
        }
    }

    func open(_ svc: Service) {
        guard let url = URL(string: "http://\(httpHost):\(svc.port)\(svc.path)") else { return }
        NSWorkspace.shared.open(url)
    }
}

// MARK: - TopTabBar

struct TopTabBar: View {
    @Binding var active: Int
    private let tabs: [(icon: String, label: String)] = [
        ("gauge.with.dots.needle.50percent", "Dashboard"),
        ("cpu",                              "Models"),
        ("square.grid.2x2",                 "Services"),
    ]

    var body: some View {
        HStack(spacing: 0) {
            ForEach(tabs.indices, id: \.self) { i in
                Button(action: { withAnimation(.easeInOut(duration: 0.12)) { active = i } }) {
                    VStack(spacing: 3) {
                        Image(systemName: tabs[i].icon)
                            .font(.system(size: 13, weight: active == i ? .semibold : .regular))
                        Text(tabs[i].label)
                            .font(.system(size: 10, weight: active == i ? .semibold : .regular))
                    }
                    .foregroundColor(active == i ? Theme.green : Theme.textMuted)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 9)
                    .background(active == i ? Theme.green.opacity(0.09) : Color.clear)
                    .overlay(
                        Rectangle().fill(active == i ? Theme.green.opacity(0.5) : Color.clear)
                            .frame(height: 1.5), alignment: .bottom
                    )
                }
                .buttonStyle(.plain)
            }
        }
    }
}

// MARK: - Dashboard

struct StatCard: View {
    let icon: String
    let label: String
    let value: String
    let unit: String
    var accent: Color = Theme.textMuted
    var dim: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 10))
                    .foregroundColor(accent.opacity(dim ? 0.4 : 0.75))
                Text(label.uppercased())
                    .font(.system(size: 9, weight: .semibold))
                    .tracking(0.5)
                    .foregroundColor(Theme.textMuted)
            }
            HStack(alignment: .lastTextBaseline, spacing: 2) {
                Text(value)
                    .font(.system(size: 17, weight: .semibold).monospacedDigit())
                    .foregroundColor(dim ? Theme.textMuted : Theme.textPrimary)
                if !unit.isEmpty {
                    Text(unit)
                        .font(.system(size: 10))
                        .foregroundColor(Theme.textMuted)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Theme.surface))
    }
}

struct DashboardView: View {
    @ObservedObject var store: Store

    private var gpu: GPUInfo? { store.dashboardData?.gpu }
    private var tokens: TokenStats? { store.dashboardData?.stats }

    private var todayGen: Int {
        let today = todayDateStr()
        return store.dashboardData?.daily?.rows?.first(where: { $0.date == today })?.generation ?? 0
    }

    private var gen7: Int {
        (store.dashboardData?.daily?.rows ?? []).suffix(7).reduce(0) { $0 + ($1.generation ?? 0) }
    }

    private var memFraction: Double {
        guard let g = gpu, let used = g.memUsedGB, let total = g.memTotalGB, total > 0 else { return 0 }
        return min(used / total, 1.0)
    }

    private var memColor: Color {
        memFraction > 0.85 ? Theme.red : memFraction > 0.65 ? Theme.amber : Theme.green
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                sectionLabel("GPU")
                HStack(spacing: 6) {
                    StatCard(icon: "cpu",            label: "Util",  value: gpu?.util  != nil ? "\(Int(gpu!.util!))" : "—",  unit: "%",  accent: Theme.green,  dim: gpu == nil)
                    StatCard(icon: "thermometer",    label: "Temp",  value: gpu?.temp  != nil ? "\(Int(gpu!.temp!))" : "—",  unit: "°C", accent: Theme.amber,  dim: gpu == nil)
                    StatCard(icon: "bolt.fill",      label: "Power", value: gpu?.power != nil ? String(format: "%.1f", gpu!.power!) : "—", unit: "W", accent: Color(red: 0.55, green: 0.75, blue: 1.0), dim: gpu == nil)
                }

                if let used = gpu?.memUsedGB, let total = gpu?.memTotalGB {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            HStack(spacing: 4) {
                                Image(systemName: "memorychip")
                                    .font(.system(size: 10))
                                    .foregroundColor(Theme.textMuted)
                                Text("MEMORY")
                                    .font(.system(size: 9, weight: .semibold))
                                    .tracking(0.5)
                                    .foregroundColor(Theme.textMuted)
                            }
                            Spacer()
                            Text(String(format: "%.1f / %.0f GB", used, total))
                                .font(.system(size: 11).monospacedDigit())
                                .foregroundColor(Theme.textPrimary)
                        }
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                RoundedRectangle(cornerRadius: 3).fill(Color.white.opacity(0.06))
                                RoundedRectangle(cornerRadius: 3).fill(memColor)
                                    .frame(width: geo.size.width * memFraction)
                            }
                        }
                        .frame(height: 5)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 9)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Theme.surface))
                }

                sectionLabel("TOKENS")
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 6), GridItem(.flexible())], spacing: 6) {
                    StatCard(icon: "sun.max",                      label: "Today",    value: fmtTokens(todayGen),                                unit: "gen",  accent: Theme.green,   dim: todayGen == 0)
                    StatCard(icon: "calendar",                     label: "7 days",   value: fmtTokens(gen7),                                    unit: "gen",  accent: Theme.amber,   dim: gen7 == 0)
                    StatCard(icon: "chart.line.uptrend.xyaxis",   label: "All-time", value: fmtTokens(tokens?.totalGen ?? 0),                    unit: "gen",  accent: Color(red: 0.55, green: 0.75, blue: 1.0), dim: tokens == nil)
                    StatCard(icon: "bolt.horizontal",              label: "Cache",    value: tokens?.cacheHitRate != nil ? "\(tokens!.cacheHitRate!)" : "—", unit: "%", accent: Color(red: 0.80, green: 0.55, blue: 1.0), dim: tokens == nil)
                }

                if store.dashboardData == nil {
                    HStack {
                        Spacer()
                        if store.fetchingStats {
                            ProgressView().scaleEffect(0.6)
                        } else {
                            Text("No data yet")
                                .font(.system(size: 11))
                                .foregroundColor(Theme.textMuted)
                        }
                        Spacer()
                    }
                    .padding(.top, 8)
                }
            }
            .padding(12)
        }
        .frame(maxHeight: 420)
    }

    @ViewBuilder
    func sectionLabel(_ text: String) -> some View {
        HStack {
            Text(text)
                .font(.system(size: 9, weight: .semibold))
                .tracking(0.8)
                .foregroundColor(Theme.textMuted)
            Rectangle().fill(Theme.divider).frame(height: 1)
        }
    }
}

// MARK: - Models

struct ModelToggleRow: View {
    let serviceId: String
    let name: String
    let subtitle: String
    let hfModel: String
    let symbol: String
    let accent: Color
    @ObservedObject var store: Store
    @State private var hovered = false

    private var isActive: Bool { store.modelStates[serviceId] ?? false }

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 9)
                    .fill(accent.opacity(isActive ? 0.15 : 0.05))
                Image(systemName: symbol)
                    .font(.system(size: 14))
                    .foregroundColor(accent.opacity(isActive ? 0.9 : 0.3))
            }
            .frame(width: 36, height: 36)

            VStack(alignment: .leading, spacing: 2) {
                Text(name)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(isActive ? Theme.textPrimary : Theme.textMuted)
                Text(subtitle)
                    .font(.system(size: 10))
                    .foregroundColor(Theme.textMuted)
                    .lineLimit(1)
                if !hfModel.isEmpty {
                    Text(hfModel)
                        .font(.system(size: 9))
                        .foregroundColor(Theme.textMuted.opacity(0.6))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }

            Spacer()

            Toggle("", isOn: Binding(
                get: { isActive },
                set: { store.toggleModel(serviceId, on: $0) }
            ))
            .toggleStyle(.switch)
            .controlSize(.small)
            .tint(Theme.green)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(RoundedRectangle(cornerRadius: 8).fill(hovered ? Theme.surfaceStrong : Theme.surface))
        .onHover { hovered = $0 }
    }
}

struct ModelsView: View {
    @ObservedObject var store: Store

    private var vllmModels: [ModelEntry] { store.dashboardData?.models ?? [] }
    private var litellmActive: Bool { store.modelStates["litellm"] ?? false }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if vllmModels.isEmpty && store.fetchingStats {
                    HStack { Spacer(); ProgressView().scaleEffect(0.7); Spacer() }
                        .padding(.top, 20)
                } else {
                    sectionLabel("MODELS")
                    VStack(spacing: 4) {
                        ForEach(vllmModels) { model in
                            ModelToggleRow(
                                serviceId: model.serviceId,
                                name: model.shortName,
                                subtitle: model.subtitle,
                                hfModel: model.hfModel,
                                symbol: model.symbol,
                                accent: Theme.green,
                                store: store
                            )
                        }
                        if vllmModels.isEmpty {
                            Text("No vllm-*.service units found")
                                .font(.system(size: 11))
                                .foregroundColor(Theme.textMuted)
                                .padding(.vertical, 8)
                        }
                    }

                    sectionLabel("ROUTER")
                    ModelToggleRow(
                        serviceId: "litellm",
                        name: "LiteLLM",
                        subtitle: "API router · port 8000",
                        hfModel: "",
                        symbol: "arrow.triangle.branch",
                        accent: Color(red: 0.55, green: 0.75, blue: 1.0),
                        store: store
                    )
                }
            }
            .padding(12)
        }
        .frame(maxHeight: 420)
    }

    @ViewBuilder
    func sectionLabel(_ text: String) -> some View {
        HStack {
            Text(text)
                .font(.system(size: 9, weight: .semibold))
                .tracking(0.8)
                .foregroundColor(Theme.textMuted)
            Rectangle().fill(Theme.divider).frame(height: 1)
        }
    }
}

// MARK: - Services (icon grid)

struct ServiceIcon: View {
    let svc: Service
    let store: Store
    @State private var hovered = false

    var body: some View {
        Button(action: { if svc.openable { store.open(svc) } }) {
            VStack(spacing: 5) {
                ZStack {
                    RoundedRectangle(cornerRadius: 13)
                        .fill(groupColor(svc.group).opacity(svc.openable ? (hovered ? 0.22 : 0.14) : 0.06))
                        .overlay(
                            RoundedRectangle(cornerRadius: 13)
                                .stroke(groupColor(svc.group).opacity(hovered && svc.openable ? 0.45 : 0.15), lineWidth: 1)
                        )
                    Image(systemName: iconName(for: svc))
                        .font(.system(size: 20))
                        .foregroundColor(groupColor(svc.group).opacity(svc.openable ? 0.9 : 0.35))
                }
                .frame(width: 52, height: 52)

                Text(svc.service)
                    .font(.system(size: 9, weight: .medium))
                    .foregroundColor(svc.openable ? Theme.textPrimary : Theme.textMuted.opacity(0.6))
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .frame(width: 68)
            }
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .scaleEffect(hovered && svc.openable ? 1.04 : 1.0)
        .animation(.easeOut(duration: 0.1), value: hovered)
        .contextMenu {
            if svc.openable {
                Button("Open in Browser") { store.open(svc) }
                Divider()
                Button("Copy URL") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString("http://\(store.httpHost):\(svc.port)\(svc.path)", forType: .string)
                }
            }
            Button("Copy :\(svc.port)") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString("\(svc.port)", forType: .string)
            }
        }
    }
}

struct ServicesView: View {
    @ObservedObject var store: Store
    @State private var activeGroup = "all"

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 8), count: 4)

    private var visibleGroups: [(key: String, label: String)] {
        groupOrder.filter { g in store.services.contains { $0.group == g.key } }
    }

    private var filteredGroups: [(key: String, label: String)] {
        activeGroup == "all" ? visibleGroups : visibleGroups.filter { $0.key == activeGroup }
    }

    var body: some View {
        VStack(spacing: 0) {
            GroupTabBar(groups: visibleGroups, active: $activeGroup)
            Divider().overlay(Theme.divider)
            if store.reachable || !store.services.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(filteredGroups, id: \.key) { g in
                            let svcs = store.services.filter { $0.group == g.key }
                            if !svcs.isEmpty {
                                sectionLabel(g.label)
                                LazyVGrid(columns: columns, spacing: 12) {
                                    ForEach(svcs) { svc in
                                        ServiceIcon(svc: svc, store: store)
                                    }
                                }
                                .padding(.horizontal, 8)
                                .padding(.bottom, 4)
                            }
                        }
                    }
                    .padding(.top, 10)
                    .padding(.bottom, 10)
                }
                .frame(maxHeight: 420)
            } else {
                offlineView
            }
        }
    }

    @ViewBuilder
    func sectionLabel(_ text: String) -> some View {
        HStack {
            Text(text.uppercased())
                .font(.system(size: 9, weight: .semibold))
                .tracking(0.8)
                .foregroundColor(Theme.textMuted)
            Rectangle().fill(Theme.divider).frame(height: 1)
        }
        .padding(.horizontal, 14)
        .padding(.top, 8)
        .padding(.bottom, 2)
    }

    var offlineView: some View {
        VStack(spacing: 10) {
            Image(systemName: "antenna.radiowaves.left.and.right.slash")
                .font(.system(size: 28))
                .foregroundColor(Theme.textMuted.opacity(0.4))
            Text("Can't reach \(store.sshHost)")
                .font(.system(size: 13, weight: .medium))
                .foregroundColor(Theme.textMuted)
            Button(action: { store.refresh() }) {
                Text("Try now")
                    .font(.system(size: 11))
                    .foregroundColor(Theme.green)
                    .padding(.horizontal, 14).padding(.vertical, 5)
                    .background(Capsule().fill(Theme.green.opacity(0.10)))
                    .overlay(Capsule().stroke(Theme.green.opacity(0.20), lineWidth: 1))
            }
            .buttonStyle(.plain)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 40)
    }
}

// MARK: - GroupTabBar (used inside Services tab)

struct GroupTabBar: View {
    let groups: [(key: String, label: String)]
    @Binding var active: String

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 3) {
                tabChip(key: "all", label: "All")
                ForEach(groups, id: \.key) { g in tabChip(key: g.key, label: g.label) }
            }
            .padding(.horizontal, 12).padding(.vertical, 6)
        }
    }

    @ViewBuilder
    func tabChip(key: String, label: String) -> some View {
        let isActive = active == key
        Button(action: { withAnimation(.easeInOut(duration: 0.12)) { active = key } }) {
            Text(label)
                .font(.system(size: 11, weight: isActive ? .semibold : .regular))
                .foregroundColor(isActive ? Theme.green : Theme.textMuted)
                .padding(.horizontal, 10).padding(.vertical, 4)
                .background(Capsule().fill(isActive ? Theme.green.opacity(0.13) : Color.clear))
                .overlay(Capsule().stroke(isActive ? Theme.green.opacity(0.25) : Color.clear, lineWidth: 1))
        }
        .buttonStyle(.plain)
    }
}

// MARK: - PanelView

struct PanelView: View {
    @ObservedObject var store: Store
    @State private var activeTab = 0

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().overlay(Theme.divider)
            TopTabBar(active: $activeTab)
            Divider().overlay(Theme.divider)

            Group {
                switch activeTab {
                case 0: DashboardView(store: store)
                case 1: ModelsView(store: store)
                default: ServicesView(store: store)
                }
            }

            Divider().overlay(Theme.divider)
            footer
        }
        .frame(width: 400)
        .background(Theme.panel)
    }

    var header: some View {
        HStack(spacing: 10) {
            ZStack {
                Circle().fill(Theme.green.opacity(0.12)).frame(width: 30, height: 30)
                Image(systemName: "bolt.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(Theme.green)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text("Spark Monitor")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(Theme.textPrimary)
                Text(store.sshHost)
                    .font(.system(size: 10))
                    .foregroundColor(Theme.textMuted)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 3) {
                HStack(spacing: 4) {
                    Circle()
                        .fill(store.reachable ? Theme.green : Theme.red)
                        .frame(width: 5, height: 5)
                    Text(store.reachable ? "online" : "offline")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundColor(store.reachable ? Theme.green : Theme.red)
                }
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background(Capsule().fill((store.reachable ? Theme.green : Theme.red).opacity(0.10)))
                if !store.services.isEmpty {
                    Text("\(store.services.count) services")
                        .font(.system(size: 10))
                        .foregroundColor(Theme.textMuted)
                }
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 11)
    }

    var footer: some View {
        HStack(spacing: 12) {
            Text(stamp)
                .font(.system(size: 10.5))
                .foregroundColor(Theme.textMuted)
            Spacer()
            if store.fetching || store.fetchingStats {
                ProgressView().scaleEffect(0.55).frame(width: 22, height: 16)
            } else {
                Button(action: { store.refresh(); store.refreshStats() }) {
                    Label("Refresh", systemImage: "arrow.clockwise")
                        .font(.system(size: 11))
                }.buttonStyle(.plain).foregroundColor(Theme.textMuted)
            }
            Button(action: { NSApp.terminate(nil) }) {
                Label("Quit", systemImage: "power").font(.system(size: 11))
            }.buttonStyle(.plain).foregroundColor(Theme.textMuted)
        }
        .padding(.horizontal, 14).padding(.vertical, 9)
    }

    var stamp: String {
        guard let d = store.lastUpdate else { return "Updating…" }
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss"
        return "Updated \(f.string(from: d))"
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate {
    let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let popover = NSPopover()
    let store = Store()
    var timer: Timer?
    var eventMonitor: Any?
    var cancellable: AnyCancellable?
    let pollSecs = Double(ProcessInfo.processInfo.environment["SPARK_POLL_SECS"] ?? "") ?? 15

    func applicationDidFinishLaunching(_ note: Notification) {
        let hosting = NSHostingController(rootView: PanelView(store: store))
        hosting.sizingOptions = [.preferredContentSize]
        popover.contentViewController = hosting
        popover.behavior = .applicationDefined
        popover.appearance = NSAppearance(named: .darkAqua)

        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "bolt.fill", accessibilityDescription: "Spark Monitor")
            button.image?.isTemplate = true
            button.action = #selector(togglePopover(_:))
            button.target = self
        }

        cancellable = store.$reachable.receive(on: RunLoop.main).sink { [weak self] reachable in
            guard let self else { return }
            let name = reachable ? "bolt.fill" : "bolt.slash"
            self.statusItem.button?.image = NSImage(systemSymbolName: name, accessibilityDescription: "Spark Monitor")
            self.statusItem.button?.image?.isTemplate = true
        }

        store.refresh()
        store.refreshStats()
        timer = Timer.scheduledTimer(withTimeInterval: pollSecs, repeats: true) { [weak self] _ in
            self?.store.refresh()
            self?.store.refreshStats()
        }
    }

    @objc func togglePopover(_ sender: Any?) {
        guard let button = statusItem.button else { return }
        if popover.isShown {
            closePopover()
        } else {
            store.refresh()
            store.refreshStats()
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            NSApp.activate(ignoringOtherApps: true)
            eventMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
                self?.closePopover()
            }
        }
    }

    func closePopover() {
        popover.performClose(nil)
        if let monitor = eventMonitor {
            NSEvent.removeMonitor(monitor)
            eventMonitor = nil
        }
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
