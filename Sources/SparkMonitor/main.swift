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
  split($4, a, ":"); p = a[length(a)] + 0;
  if (p < 1 || p >= 32768 || p == 22 || p == 25 || p == 53 || p == 631 || p == 5353) next;
  addr = $4; sub(/:[^:]+$/, "", addr);
  c = ""; if (match($0, /users:\(\("[^"]+"/)) c = substr($0, RSTART+9, RLENGTH-10);
  pid = ""; if (match($0, /pid=[0-9]+/)) pid = substr($0, RSTART+4, RLENGTH-4);
  if (!(p in seen)) { seen[p] = 1; order[++n] = p }
  if (addr != "127.0.0.1" && addr != "[::1]") net[p] = 1;
  if (addr ~ /%tailscale/) ts[p] = 1;
  if (pid != "" && !(p in pids)) { pids[p] = pid; cmds[p] = c }
} END {
  for (i = 1; i <= n; i++) { p = order[i]
    printf "%s|%s|%s|%s|%s\n", p, cmds[p], (p in net) ? 1 : 0, pids[p], (p in ts) ? 1 : 0 }
}' | sort -t'|' -k1,1n)
[ -z "$rows" ] && { echo '[]'; exit 0; }
tmp=$(mktemp -d)
if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
  docker ps --format '{{.Names}}\t{{.Label "com.docker.compose.project"}}\t{{.Label "com.docker.compose.service"}}\t{{.Label "com.docker.compose.project.working_dir"}}\t{{.Ports}}' 2>/dev/null | \
    awk -F'\t' '{
      name=$1; proj=$2; svc=$3; wd=$4; ports=$5;
      if (proj == "docker" || proj == "compose") {
        n = split(wd, parts, "/");
        if (n >= 2 && parts[n-1] != "") proj = parts[n-1];
      }
      while (match(ports, /[0-9]+->[0-9]+/)) {
        chunk = substr(ports, RSTART, RLENGTH); ports = substr(ports, RSTART+RLENGTH);
        split(chunk, a, "->"); split(a[1], b, ":");
        printf "%s\t%s\t%s\t%s\n", b[length(b)], name, proj, svc
      }
    }' > "$tmp/docker_ports"
  docker ps --filter "network=host" --format '{{.Names}}' 2>/dev/null | \
    while read -r cname; do
      cmd=$(docker inspect --format '{{join .Config.Cmd " "}}' "$cname" 2>/dev/null)
      port=$(printf '%s' "$cmd" | grep -oE -- '--port [0-9]+' | grep -oE '[0-9]+$' | head -1)
      [ -n "$port" ] && printf '%s\t%s\t\t\n' "$port" "$cname"
    done >> "$tmp/docker_ports"
fi
fmt_container() {
  local n="$1" proj="$2" svc="$3"
  case "$n" in
    mcpo-*)     printf 'MCP · %s' "${n#mcpo-}"; return;;
    open-webui) printf 'Open WebUI'; return;;
    searxng)    printf 'SearXNG'; return;;
    *postgres*|*-pg|pg-*) printf 'PostgreSQL'; return;;
    *mysql*)    printf 'MySQL'; return;;
    *redis*)    printf 'Redis'; return;;
    *mongo*)    printf 'MongoDB'; return;;
  esac
  if [ -n "$proj" ] && [ -n "$svc" ]; then
    printf '%s · %s' \
      "$(printf '%s' "$proj" | awk '{print toupper(substr($0,1,1)) substr($0,2)}')" \
      "$(printf '%s' "$svc" | tr '_' ' ')"
    return
  fi
  printf '%s' "$n" | sed 's/-[0-9]*$//' | tr '-' ' ' | \
    awk '{for(i=1;i<=NF;i++){$i=toupper(substr($i,1,1)) substr($i,2)}; print}'
}
name_from_cwd() {
  local d; d=$(cat "$tmp/${1}.cwd" 2>/dev/null)
  while [ -n "$d" ] && [ "$d" != "/" ]; do
    local b; b=$(basename "$d"); d=$(dirname "$d")
    case "$b" in ''|.|src|dist|lib|app|server|backend|frontend|services|ui|bin|build|workspaces) ;;
      *) printf '%s' "$b" && return;;
    esac
  done
}
name_from_cmdline() {
  local cl; cl=$(cat "$tmp/${1}.cmdline" 2>/dev/null) || return
  [ -z "$cl" ] && return
  local engine=""
  case "$cl" in *"vllm serve"*) engine="vLLM";; *sglang*) engine="SGLang";; *llama-server*) engine="llama.cpp";; esac
  if [ -n "$engine" ]; then
    local m; m=$(printf '%s' "$cl" | grep -oE -- '--served-model-name[ =][^ ]+' | sed 's/^--served-model-name[ =]//' | head -1)
    [ -n "$m" ] && printf '%s · %s' "$engine" "$m" || printf '%s' "$engine"
    return
  fi
  printf '%s' "$cl" | grep -q 'litellm'  && printf 'LiteLLM'  && return
  printf '%s' "$cl" | grep -q 'jupyter'  && printf 'Jupyter'  && return
  if printf '%s' "$cl" | grep -qE '(^| )(node|/usr/bin/node) '; then
    local script; script=$(printf '%s' "$cl" | tr ' ' '\n' | grep -E '\.(mjs|cjs|js|ts)$' | grep -v node_modules | head -1)
    if [ -n "$script" ]; then
      local dir; dir=$(basename "$(dirname "$script")")
      case "$dir" in .|bin|src|dist|lib|app|scripts) ;; *) printf '%s' "$dir" && return;; esac
    fi
    name_from_cwd "$1"
    return
  fi
  if printf '%s' "$cl" | grep -qE '^[^ ]*(python[0-9.]*|uvicorn|gunicorn) '; then
    local a eb
    for a in $cl; do
      case "$a" in -*|[0-9]*|*:*) continue;; esac
      eb=$(basename "$a")
      case "$eb" in
        python*|uvicorn|gunicorn|app|main|run|server) continue;;
        *.py) eb="${eb%.py}"
              case "$eb" in app|main|run|server) continue;; esac
              printf '%s' "$eb"; return;;
        *) printf '%s' "$eb"; return;;
      esac
    done
    name_from_cwd "$1"
    return
  fi
}
ps -eo pid=,args= 2>/dev/null > "$tmp/ps"
while IFS='|' read -r port cmd net pid ts; do
  printf '%s' "$net" > "$tmp/${port}.net"
  [ "$ts" = 1 ] && : > "$tmp/${port}.ts"
  [ -z "$pid" ] && pid=$(awk -v p="$port" '$0 ~ ("--port[ =]" p "( |$)") { print $1; exit }' "$tmp/ps")
  if [ -n "$pid" ]; then
    tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null > "$tmp/${port}.cmdline"
    readlink "/proc/$pid/cwd" 2>/dev/null > "$tmp/${port}.cwd"
    cg=$(cat "/proc/$pid/cgroup" 2>/dev/null)
    unit=$(printf '%s' "$cg" | grep -oE '[^/]+\.service' | grep -v '^user@' | tail -1)
    if [ -n "$unit" ]; then
      case "$cg" in *user@*) scope=--user;; *) scope=--system;; esac
      desc=$(systemctl "$scope" show -p Description --value "$unit" 2>/dev/null | sed 's/ *(.*)$//')
      [ -n "$desc" ] && [ "$desc" != "$unit" ] && printf '%s' "$desc" > "$tmp/${port}.unit"
    fi
  fi
done <<< "$rows"
while IFS='|' read -r port cmd net pid ts; do
  (
    curl -s -m "$PROBE_TIMEOUT" "http://127.0.0.1:$port/" 2>/dev/null \
      | head -c 16384 > "$tmp/${port}.body"
    if [ -s "$tmp/${port}.body" ]; then
      printf '1' > "$tmp/${port}.http"
    else
      rm -f "$tmp/${port}.body"
    fi
    if [ -f "$tmp/${port}.http" ]; then
      models=$(curl -s -m 1 "http://127.0.0.1:$port/v1/models" 2>/dev/null)
      printf '%s' "$models" | grep -q '"object"[[:space:]]*:[[:space:]]*"list"' && \
        printf '%s' "$models" > "$tmp/${port}.vllm"
      tags=$(curl -s -m 1 "http://127.0.0.1:$port/api/tags" 2>/dev/null)
      printf '%s' "$tags" | grep -q '"models"' && \
        printf '%s' "$tags" > "$tmp/${port}.ollama"
    fi
  ) &
done <<< "$rows"
wait
extract_title() {
  sed -n 's/.*<title[^>]*>\([^<]*\)<\/title>.*/\1/Ip' "$1" 2>/dev/null | head -1 | \
    sed 's/^[[:space:]]*//;s/[[:space:]]*$//'
}
match_title() {
  local t="$1"
  case "$t" in
    *"Open WebUI"*)            echo "Open WebUI|ui|/";;
    *"AnythingLLM"*)           echo "AnythingLLM|ui|/";;
    *"Lobe Chat"*)             echo "Lobe Chat|ui|/";;
    *"Jan"*)                   echo "Jan|ui|/";;
    *"text-generation-webui"*) echo "oobabooga|ui|/";;
    *"LiteLLM"*)               echo "LiteLLM|inference|/";;
    *"LocalAI"*)               echo "LocalAI|inference|/";;
    *"Stable Diffusion"*)      echo "Stable Diffusion|ui|/";;
    *"ComfyUI"*)               echo "ComfyUI|ui|/";;
    *"InvokeAI"*)              echo "InvokeAI|ui|/";;
    *"Flowise"*)               echo "Flowise|orchestration|/";;
    *"LangFlow"*)              echo "LangFlow|orchestration|/";;
    *"n8n"*)                   echo "n8n|orchestration|/";;
    *"Dify"*)                  echo "Dify|orchestration|/";;
    *"JupyterLab"*)            echo "JupyterLab|data|/";;
    *"Jupyter"*)               echo "Jupyter|data|/";;
    *"Grafana"*)               echo "Grafana|data|/";;
    *"Prometheus"*)            echo "Prometheus|data|/";;
    *"Netdata"*)               echo "Netdata|data|/";;
    *"pgAdmin"*)               echo "pgAdmin|data|/";;
    *"Metabase"*)              echo "Metabase|data|/";;
    *"code-server"*)           echo "code-server|tools|/";;
    *"Gitea"*)                 echo "Gitea|tools|/";;
    *"Portainer"*)             echo "Portainer|tools|/";;
    *"Traefik"*)               echo "Traefik|tools|/";;
    *"SearXNG"*)               echo "SearXNG|tools|/";;
    *"Whoogle"*)               echo "Whoogle|tools|/";;
    *) echo "";;
  esac
}
classify_group() {
  local port="$1" cmd="$2" http="$3"
  case "$port" in
    5432|3306|6379|27017|5984|9200) echo data; return;;
  esac
  case "$cmd" in
    postgres|mysqld|redis*|mongod) echo data; return;;
    ollama) echo inference; return;;
  esac
  case "$(cat "$tmp/${port}.cmdline" 2>/dev/null)" in
    *openhands*|*agent-server*) echo orchestration; return;;
  esac
  [ "$http" = 1 ] && { echo ui; return; }
  echo service
}
printf '['
first=1
while IFS='|' read -r port cmd net pid ts; do
  [ -z "$port" ] && continue
  http=0; [ -f "$tmp/${port}.http" ] && http=1
  network=1; [ -f "$tmp/${port}.net" ] && network=$(cat "$tmp/${port}.net")
  cmdline=$(cat "$tmp/${port}.cmdline" 2>/dev/null)
  name=""; group=""; path=""; notes_override=""; model_server=0
  if [ -f "$tmp/docker_ports" ]; then
    dline=$(awk -F'\t' -v p="$port" '$1==p{print; exit}' "$tmp/docker_ports")
    dname=$(printf '%s' "$dline" | cut -f2)
    if [ -n "$dname" ]; then
      formatted=$(fmt_container "$dname" "$(printf '%s' "$dline" | cut -f3)" "$(printf '%s' "$dline" | cut -f4)")
      if [ -n "$formatted" ]; then
        name="$formatted"
        case "$dname" in
          mcpo-*) group="mcp";;
          open-webui|*webui*) group="ui";;
          searxng|whoogle) group="tools";;
          *postgres*|*pg*|*mysql*|*redis*|*mongo*) group="data";;
          *) ;; # leave empty: classify_group puts HTTP services under ui
        esac
      fi
    fi
  fi
  case "$cmdline" in
    *"vllm serve"*|*sglang*|*llama-server*)
      name=$(name_from_cmdline "$port"); group="inference"; model_server=1;;
  esac
  if [ "$http" = 1 ] && [ "$model_server" = 0 ]; then
    if [ -f "$tmp/${port}.vllm" ]; then
      group="inference"; path=""
      case "$cmdline" in
        *litellm*) name="LiteLLM";;
        "") model_id=$(grep -o '"id":"[^"]*"' "$tmp/${port}.vllm" 2>/dev/null | head -1 | cut -d'"' -f4)
            [ -z "$name" ] && { name="${model_id:+vLLM · $model_id}"; name="${name:-vLLM}"; };;
      esac
    elif [ -f "$tmp/${port}.ollama" ]; then
      model_names=$(grep -o '"name":"[^"]*"' "$tmp/${port}.ollama" 2>/dev/null \
        | cut -d'"' -f4 | head -3 | paste -sd ',' - 2>/dev/null)
      name="Ollama"; group="inference"; path=""
      [ -n "$model_names" ] && notes_override="$model_names"
    elif [ -z "$name" ] && [ -f "$tmp/${port}.body" ]; then
      title=$(extract_title "$tmp/${port}.body")
      if [ -n "$title" ]; then
        sig=$(match_title "$title")
        if [ -n "$sig" ]; then
          name=$(printf '%s' "$sig" | cut -d'|' -f1)
          group=$(printf '%s' "$sig" | cut -d'|' -f2)
          path=$(printf '%s' "$sig" | cut -d'|' -f3)
        else
          name="$title"; group="ui"; path="/"
        fi
        if grep -qxF "$name" "$tmp/titles_seen" 2>/dev/null; then
          cl_name=$(name_from_cmdline "$port")
          [ -n "$cl_name" ] && name="$cl_name"
        else
          printf '%s\n' "$name" >> "$tmp/titles_seen"
        fi
      fi
    fi
    if ! [ -f "$tmp/${port}.vllm" ] && ! [ -f "$tmp/${port}.ollama" ]; then
      path="/"
    fi
    [ "$network" = 0 ] && path=""
  fi
  if [ -z "$name" ] && [ -s "$tmp/${port}.unit" ]; then
    unit_desc=$(cat "$tmp/${port}.unit")
    if ! grep -qxF "$unit_desc" "$tmp/units_seen" 2>/dev/null; then
      name="$unit_desc"; printf '%s\n' "$unit_desc" >> "$tmp/units_seen"
    fi
  fi
  if [ -z "$name" ]; then
    cl_name=$(name_from_cmdline "$port")
    [ -n "$cl_name" ] && name="$cl_name"
  fi
  if [ -z "$name" ]; then
    case "$port" in
      3350) name="xrdp · sesman";;
      3389) name="xrdp · RDP";;
      5900|5901) name="VNC";;
    esac
  fi
  if [ -z "$name" ] && [ -z "$pid" ] && [ -f "$tmp/${port}.ts" ]; then
    name="Tailscale Serve"; group="tools"
  fi
  [ -z "$name" ] && name="${cmd:-port $port}"
  [ -z "$group" ] && group=$(classify_group "$port" "$cmd" "$http")
  if [ -n "$notes_override" ]; then
    notes="$notes_override"
  else
    notes=""; [ -n "$cmd" ] && notes="process: $cmd"
  fi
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
  # A unit whose start script is gone can't be started: leave it out.
  { [ -n "$script" ] && [ -f "$script" ]; } || continue
  hf_model=''; served=''; port=0; kind=inference; desc=''
  if [ -n "$script" ] && [ -f "$script" ]; then
    hf_model=$(grep -oE '^exec vllm serve [^ ]+' "$script" | awk '{print $4}')
    [ -z "$hf_model" ] && hf_model=$(grep -oE -- '--model-path [^ ]+' "$script" | awk '{print $2; exit}')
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
models_json="${models_json}]"
litellm_s=$(systemctl --user is-active litellm.service 2>/dev/null); [ -z "$litellm_s" ] && litellm_s=inactive
hf_models=$(python3 -c '
import json,os,glob
hf=os.path.expanduser("~/.cache/huggingface/hub")
out=[]
if os.path.isdir(hf):
  for d in sorted(glob.glob(os.path.join(hf,"models--*"))):
    rid=os.path.basename(d).replace("models--","").replace("--","/")
    sdir=os.path.join(d,"snapshots")
    if not os.path.isdir(sdir): continue
    es=[e for e in os.listdir(sdir) if os.path.isdir(os.path.join(sdir,e))]
    if not es: continue
    es.sort(key=lambda s:os.path.getmtime(os.path.join(sdir,s)),reverse=True)
    sd=os.path.join(sdir,es[0])
    arch="";dt="";qm="";tb=0
    cp=os.path.join(sd,"config.json")
    if os.path.isfile(cp):
      try:
        c=json.load(open(cp))
        arch=(c.get("architectures") or [""])[0]
        dt=c.get("torch_dtype","")
        qc=c.get("quantization_config",{})
        qm=qc.get("quant_method","")
      except: pass
    ip=os.path.join(sd,"model.safetensors.index.json")
    if os.path.isfile(ip):
      try: tb=int(json.load(open(ip)).get("metadata",{}).get("total_size",0))
      except: pass
    elif os.path.isfile(os.path.join(sd,"model.safetensors")):
      tb=os.path.getsize(os.path.join(sd,"model.safetensors"))
    out.append({"repoId":rid,"arch":arch,"dtype":dt,"quantMethod":qm,"totalBytes":tb})
print(json.dumps(out))
' 2>/dev/null)
[ -z "$hf_models" ] && hf_models='[]'
# Fleet view: model servers running right now (however they were started) with
# live vLLM load, usage and speed over 1h/24h/7d/30d, and recent clients.
# Speed history: one sample of each vLLM's counters a minute, kept 31 days in
# ~/.cache/spark-monitor on the host (vLLM counters only cover its uptime).
# Token totals per window come from the DGX token tracker (:3737).
fleet=$(python3 -c '
import json,os,re,subprocess,time,urllib.request
from datetime import datetime,timedelta
now=time.time()
def sh(*a):
  try: return subprocess.run(a,capture_output=True,text=True,timeout=5).stdout
  except Exception: return ""
def get(url,headers=None,timeout=3):
  try:
    with urllib.request.urlopen(urllib.request.Request(url,headers=headers or {}),timeout=timeout) as r:
      return r.status,r.read().decode("utf-8","replace")
  except Exception: return 0,""
ps=sh("ps","-eo","pid=,etimes=,args=").splitlines()
aliases={}
for line in ps:
  m=re.search(r"litellm.*--config[ =](\S+)",line)
  if not m: continue
  cur=None
  try:
    for l in open(m.group(1)):
      n=re.match(r"\s*-\s*model_name:\s*(\S+)",l)
      if n: cur=n.group(1).strip("\"\x27")
      b=re.search(r"api_base:\s*\S*?:(\d+)",l)
      if b and cur: aliases.setdefault(int(b.group(1)),[]).append(cur)
  except Exception: pass
  break
containers={}
for l in sh("docker","ps","--no-trunc","--format","{{.ID}} {{.Names}}").splitlines():
  p=l.split(" ",1)
  if len(p)==2: containers[p[0]]=p[1]
cache=os.path.expanduser("~/.cache/spark-monitor"); os.makedirs(cache,exist_ok=True)
def metric(text,name):
  tot=None
  for m in re.finditer(r"^"+re.escape(name)+r"(?:\{[^}]*\})? ([0-9.eE+-]+)$",text,re.M):
    tot=(tot or 0)+float(m.group(1))
  return tot
KEYS=("gen","prompt","itl_s","itl_n","ttft_s","ttft_n")
def deltas(samples,since):
  # Sum counter increases between consecutive samples after since; a drop
  # means the server restarted, so the new value is the increase.
  d=dict.fromkeys(KEYS,0.0); first=None; prev=None
  for s in samples:
    if s["t"]<since: prev=s; continue
    if prev is not None:
      if first is None: first=prev["t"]
      for k in KEYS:
        a,b=prev.get(k,0),s.get(k,0); d[k]+=b-a if b>=a else b
    prev=s
  d["covered"]=(samples[-1]["t"]-first) if (first is not None and samples) else 0
  return d
running=[]; speed={}
for line in ps:
  f=line.split()
  if len(f)<4: continue
  pid,up,args=f[0],int(f[1]),f[2:]
  if int(pid) in (os.getpid(),os.getppid()): continue
  engine=None; model=""
  for i,a in enumerate(args):
    if os.path.basename(a)=="vllm" and i+1<len(args) and args[i+1]=="serve":
      engine="vLLM"
      if i+2<len(args) and not args[i+2].startswith("-"): model=args[i+2]
      break
    if a=="sglang.launch_server" or (os.path.basename(a)=="sglang" and i+1<len(args) and args[i+1]=="serve"): engine="SGLang"; break
    if os.path.basename(a)=="llama-server": engine="llama.cpp"; break
  if not engine or os.path.basename(args[0]) in ("bash","sh","zsh"): continue
  def opt(*names):
    for i,a in enumerate(args):
      for n in names:
        if a==n and i+1<len(args): return args[i+1]
        if a.startswith(n+"="): return a.split("=",1)[1]
    return ""
  model=opt("--model","--model-path","-m") or model
  port=int(opt("--port") or 8000)
  if any(r["port"]==port for r in running): continue
  r=re.search(r"models--([^/]+)--([^/]+)",model)
  repo=f"{r.group(1)}/{r.group(2)}" if r else (model if re.fullmatch(r"[\w.-]+/[\w.-]+",model) else "")
  served=opt("--served-model-name") or (repo.split("/")[-1] if repo else os.path.basename(model.rstrip("/")))
  cg=""
  try: cg=open(f"/proc/{pid}/cgroup").read()
  except Exception: pass
  container=""
  d=re.search(r"docker[-/]([0-9a-f]{64})",cg)
  if d: container=containers.get(d.group(1),d.group(1)[:12])
  u=[x for x in re.findall(r"([^/\s]+)\.service",cg) if not x.startswith("user@")]
  healthy=get(f"http://127.0.0.1:{port}/health",timeout=2)[0]==200
  entry={"name":served,"repoId":repo,"engine":engine,"port":port,"uptime":up,
    "container":container,"unit":u[-1] if u else "","healthy":healthy,"aliases":aliases.get(port,[])}
  if engine=="vLLM":
    key=opt("--api-key")
    st,text=get(f"http://127.0.0.1:{port}/metrics",{"Authorization":"Bearer "+key} if key else {})
    if st==200:
      entry["requestsRunning"]=int(metric(text,"vllm:num_requests_running") or 0)
      entry["requestsWaiting"]=int(metric(text,"vllm:num_requests_waiting") or 0)
      kv=metric(text,"vllm:kv_cache_usage_perc")
      if kv is None: kv=metric(text,"vllm:gpu_cache_usage_perc")
      entry["kvCache"]=kv or 0
      sample={"t":now,"gen":metric(text,"vllm:generation_tokens_total") or 0,
        "prompt":metric(text,"vllm:prompt_tokens_total") or 0,
        "itl_s":metric(text,"vllm:inter_token_latency_seconds_sum") or metric(text,"vllm:time_per_output_token_seconds_sum") or 0,
        "itl_n":metric(text,"vllm:inter_token_latency_seconds_count") or metric(text,"vllm:time_per_output_token_seconds_count") or 0,
        "ttft_s":metric(text,"vllm:time_to_first_token_seconds_sum") or 0,
        "ttft_n":metric(text,"vllm:time_to_first_token_seconds_count") or 0}
      # Since the server started: per-request decode speed and time to first token.
      if sample["itl_s"]>0: entry["decodeTokS"]=sample["itl_n"]/sample["itl_s"]
      if sample["ttft_n"]>0: entry["ttftSec"]=sample["ttft_s"]/sample["ttft_n"]
      path=os.path.join(cache,f"vllm-{port}.jsonl")
      samples=[]
      try:
        for l in open(path):
          try: samples.append(json.loads(l))
          except Exception: pass
      except FileNotFoundError: pass
      samples=[s for s in samples if s.get("t",0)>=now-31*86400]
      if not samples or now-samples[-1]["t"]>=55:
        samples.append(sample)
        tmp=path+".tmp"
        with open(tmp,"w") as fh:
          for s in samples: fh.write(json.dumps(s)+"\n")
        os.replace(tmp,path)
      # Live generation rate: latest counters against the newest sample at
      # least 50 s older (falls back to nothing on a fresh history).
      older=[s for s in samples if s["t"]<=now-50]
      if older:
        o=older[-1]; dg=sample["gen"]-o["gen"]
        entry["genTokS"]=(dg if dg>=0 else sample["gen"])/(now-o["t"])
      speed[port]=samples+([sample] if samples[-1] is not sample else [])
  running.append(entry)
running.sort(key=lambda x:x["port"])
# Usage windows. Tokens/requests: tracker hourly (last 24 h) and daily rows.
_,hourly=get("http://127.0.0.1:3737/api/hourly")
today=datetime.now().date()
start=(today-timedelta(days=29)).isoformat()
_,daily=get(f"http://127.0.0.1:3737/api/daily?start={start}&end={today.isoformat()}")
try: hrows=json.loads(hourly).get("rows",[])
except Exception: hrows=[]
try: drows=json.loads(daily).get("rows",[])
except Exception: drows=[]
def tot(rows): return {k:sum(r.get(k,0) or 0 for r in rows) for k in ("prompt","generation","requests")}
frac=datetime.now().minute/60
h1=tot(hrows[-1:]); prev=tot(hrows[-2:-1])
last_hour={k:h1[k]+prev[k]*(1-frac) for k in h1}
windows=[]
spans=[("1h",3600,last_hour),("24h",86400,tot(hrows[-24:])),("7d",7*86400,tot(drows[-7:])),("30d",30*86400,tot(drows[-30:]))]
for label,secs,t in spans:
  w={"label":label,"seconds":secs,"genTokens":int(t["generation"]),"promptTokens":int(t["prompt"]),
     "requests":int(t["requests"]),"avgGenTokS":t["generation"]/secs}
  # Speed from vLLM samples, summed over every vLLM server.
  agg=dict.fromkeys(KEYS,0.0); cov=0
  for samples in speed.values():
    d=deltas(samples,now-secs); cov=max(cov,d["covered"])
    for k in KEYS: agg[k]+=d[k]
  if agg["itl_n"]>0 and agg["itl_s"]>0: w["decodeTokS"]=agg["itl_n"]/agg["itl_s"]
  if agg["ttft_n"]>0: w["ttftSec"]=agg["ttft_s"]/agg["ttft_n"]
  w["speedCoverage"]=min(cov,secs)
  windows.append(w)
# Clients seen in the last 7 days, most recent first (totals are all-time).
_,cl=get("http://127.0.0.1:3737/api/clients")
clients=[]
try:
  for r in json.loads(cl).get("rows",[]):
    seen=datetime.fromisoformat(r.get("lastSeen","").replace("Z","+00:00")).timestamp()
    if now-seen>7*86400: continue
    clients.append({"name":r.get("name",""),"userAgent":r.get("userAgent",""),
      "requests":r.get("requests",0),"genTokens":r.get("generationTokens",0),
      "promptTokens":r.get("promptTokens",0),"lastSeenAgo":int(now-seen)})
except Exception: pass
clients.sort(key=lambda c:c["lastSeenAgo"])
print(json.dumps({"running":running,"windows":windows,"clients":clients[:6]}))
' 2>/dev/null)
[ -z "$fleet" ] && fleet='{"running":[],"windows":[],"clients":[]}'
printf '{"gpu":%s,"stats":%s,"daily":%s,"models":%s,"litellm":"%s","hfModels":%s,"fleet":%s}' \
  "$gpu" "$stats" "$daily" "$models_json" "$litellm_s" "$hf_models" "$fleet"
"""#

// MARK: - Theme

enum Theme {
    static let green  = Color(red: 118/255, green: 185/255, blue: 0)
    static let red    = Color(red: 0.886, green: 0.333, blue: 0.310)
    static let amber  = Color(red: 1.0,  green: 0.72, blue: 0.20)
    static let panel  = Color(red: 0.11, green: 0.11, blue: 0.12)
    static let surface       = Color(white: 1, opacity: 0.045)
    static let surfaceStrong = Color(white: 1, opacity: 0.08)
    static let rowHover  = Color.white.opacity(0.07)
    static let divider   = Color.white.opacity(0.06)
    static let textPrimary = Color(white: 0.95)
    static let textMuted   = Color(white: 0.45)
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

struct MetricStat: Codable {
    let label: String?
    let unit: String?
    let current: Double?
    let min: Double?
    let max: Double?
    let avg: Double?
    let p95: Double?
    let total: Double?
    let status: String?   // "ok", "warn", "crit"; nil when no threshold applies
}

// /api/gpu from dgx-token-tracker: each metric is an object (current, min, max, avg, p95, status) over `window`.
// The computed properties keep the old flat names for the views.
struct GPUInfo: Codable {
    let ok: Bool?
    let gpu: String?
    let model: String?
    let window: String?
    let metrics: [String: MetricStat]?

    var name: String? { gpu }
    var util: Double? { metrics?["util"]?.current }
    var temp: Double? { metrics?["temp"]?.current }
    var power: Double? { metrics?["power"]?.current }
    var clockMhz: Double? { metrics?["clockMhz"]?.current }
    var socTemp: Double? { metrics?["soc"]?.current }
    var fanRpm: Double? { metrics?["fan"]?.current }
    var memUsedGB: Double? { metrics?["memory"]?.current }
    var memTotalGB: Double? { metrics?["memory"]?.total }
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
    let hfModels: [HFModel]?
    let fleet: Fleet?
}

struct Fleet: Codable {
    let running: [RunningModel]
    let windows: [UsageWindow]
    let clients: [ClientUsage]
}

// Usage over one window (1h, 24h, 7d, 30d). Tokens and requests come from the
// token tracker; decode speed and TTFT from vLLM samples kept on the host, so
// they only exist for the part of the window that history covers.
struct UsageWindow: Codable, Identifiable {
    let label: String
    let seconds: Int
    let genTokens: Int
    let promptTokens: Int
    let requests: Int
    let avgGenTokS: Double        // generated tokens / window length (wall clock)
    let decodeTokS: Double?       // per-request generation speed
    let ttftSec: Double?
    let speedCoverage: Double     // seconds of the window with speed samples
    var id: String { label }
    var speedPartial: Bool { decodeTokS != nil && speedCoverage < Double(seconds) * 0.9 }
}

struct ClientUsage: Codable, Identifiable {
    let name: String
    let userAgent: String
    let requests: Int
    let genTokens: Int
    let promptTokens: Int
    let lastSeenAgo: Int
    var id: String { name }
}

// A model server that is up right now, however it was started.
struct RunningModel: Codable, Identifiable {
    let name: String        // --served-model-name
    let repoId: String      // org/name, when it can be read from the model path
    let engine: String      // vLLM, SGLang, llama.cpp
    let port: Int
    let uptime: Int         // seconds
    let container: String   // docker container name, if any
    let unit: String        // systemd unit, if any
    let healthy: Bool       // GET /health answered 200
    let aliases: [String]   // LiteLLM model names routed to this port
    // vLLM only:
    let requestsRunning: Int?
    let requestsWaiting: Int?
    let kvCache: Double?    // 0...1
    let genTokS: Double?    // generation rate over the last minute or so
    let decodeTokS: Double? // per-request decode speed since the server started
    let ttftSec: Double?    // mean time to first token since the server started
    var id: Int { port }

    var origin: String {
        if !container.isEmpty { return "docker \(container)" }
        if !unit.isEmpty { return unit }
        return "process"
    }
}

func fmtUptime(_ s: Int) -> String {
    let d = s / 86_400, h = (s % 86_400) / 3_600, m = (s % 3_600) / 60
    if d > 0 { return "\(d)d \(h)h" }
    if h > 0 { return "\(h)h \(m)m" }
    return "\(m)m"
}

struct HFModel: Codable, Identifiable {
    let repoId: String
    let arch: String
    let dtype: String
    let quantMethod: String
    let totalBytes: Int
    var id: String { repoId }

    var sizeGB: Double { Double(totalBytes) / 1_073_741_824 }
    var estimatedVRAM: Double { sizeGB * 1.2 }

    var shortName: String {
        var name = repoId.split(separator: "/").last.map(String.init) ?? repoId
        for suffix in ["-NVFP4", "-FP8-dynamic", "-FP8", "-dynamic", "-A4B", "-A3B", "-A10B", "_R"] {
            name = name.replacingOccurrences(of: suffix, with: "")
        }
        return name
    }

    var quantTag: String? {
        let r = repoId.lowercased()
        if r.contains("nvfp4")  { return "NVFP4" }
        if r.contains("-fp8")   { return "FP8" }
        if r.contains("-gptq")  { return "GPTQ" }
        if r.contains("-awq")   { return "AWQ" }
        if r.contains("-gguf")  { return "GGUF" }
        if !quantMethod.isEmpty {
            switch quantMethod.lowercased() {
            case "fp8":  return "FP8"
            case "gptq": return "GPTQ"
            case "awq":  return "AWQ"
            case "bnb":  return "INT4"
            case "compressed-tensors", "modelopt": return nil
            default: return nil
            }
        }
        switch dtype {
        case "float16":  return "FP16"
        case "bfloat16": return "BF16"
        case "float32":  return "FP32"
        default: return nil
        }
    }

    var isMoE: Bool {
        arch.lowercased().contains("moe") || repoId.lowercased().contains("moe")
    }

    var typeTag: String {
        let a = arch.lowercased()
        let r = repoId.lowercased()
        if a.contains("embedding") || r.contains("embed") || a.contains("bertmodel") || r.contains("miniLM".lowercased()) { return "Embed" }
        if a.contains("ranking") || a.contains("rerank") || r.contains("rerank") || r.contains("cross-encoder") { return "Rerank" }
        if a.contains("conditionalgeneration") && !isMoE && (r.contains("gemma") || r.contains("llava") || r.contains("paligemma")) { return "VLM" }
        if a.contains("vision") || a.contains("vlm") || r.contains("vl-") || r.contains("-vl") { return "VLM" }
        return "LLM"
    }

    var domainTag: String? {
        let r = repoId.lowercased()
        if r.contains("coder") || r.contains("-code-") || r.contains("code-") { return "Code" }
        if r.contains("math") { return "Math" }
        return nil
    }

    var extraTags: [String] {
        var tags: [String] = []
        if isMoE { tags.append("MoE") }
        if repoId.lowercased().contains("instruct") { tags.append("Instruct") }
        return tags
    }

    var paramTag: String? {
        let r = repoId
        let patterns: [(String, String)] = [
            ("0.5B", "0.5B"), ("0.6B", "0.6B"), ("1.5B", "1.5B"), ("1B", "1B"), ("2B", "2B"), ("3B", "3B"),
            ("7B", "7B"), ("8B", "8B"), ("14B", "14B"), ("26B", "26B"), ("27B", "27B"),
            ("32B", "32B"), ("35B", "35B"), ("70B", "70B"), ("72B", "72B"),
            ("80B", "80B"), ("122B", "122B"), ("405B", "405B"),
        ]
        for (pat, label) in patterns.reversed() {
            if r.contains("-\(pat)") || r.contains("_\(pat)") { return label }
        }
        if totalBytes > 0 {
            let gb = sizeGB
            if gb < 0.5  { return nil }
            if gb < 2    { return "~1B" }
            if gb < 5    { return "~3B" }
            if gb < 10   { return "~7B" }
            if gb < 20   { return "~14B" }
            if gb < 45   { return "~32B" }
            if gb < 85   { return "~72B" }
            return ">100B"
        }
        return nil
    }
}

struct ModelEntry: Codable, Identifiable {
    let serviceId: String
    let hfModel: String
    let servedName: String
    let description: String
    let port: Int
    let active: Bool
    let kind: String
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

// Live state of the main vLLM server, from the token tracker's /api/now (sampled every 2 s on the DGX).
struct NowInfo: Codable {
    var configured: Bool? = nil
    var up: Bool? = nil
    var model: String? = nil
    var running: Int? = nil
    var waiting: Int? = nil
    var kvPct: Double? = nil
    var tokPerSec: Double? = nil
    var peak: Double? = nil
    var series: [Double]? = nil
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
    @Published var now: NowInfo?
    // Set by the app delegate; the live card polls only while the panel is open.
    var panelVisible = false

    // Wi-Fi link to the DGX occasionally misses a single SSH probe; require
    // consecutive failures before flipping the menu bar icon to offline.
    private var consecutiveFailures = 0
    private let offlineThreshold = 2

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
                if ok {
                    self.consecutiveFailures = 0
                    self.reachable = true
                    self.services = list
                    self.lastUpdate = Date()
                    self.offlineSince = nil
                } else {
                    self.consecutiveFailures += 1
                    if self.consecutiveFailures >= self.offlineThreshold {
                        self.reachable = false
                        if self.offlineSince == nil { self.offlineSince = Date() }
                    }
                }
            }
        }
    }

    private func fetchServices() -> (Bool, [Service]) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        let base = ["-o", "ConnectTimeout=6", "-o", "BatchMode=yes", sshHost]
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
        proc.arguments = ["-o", "ConnectTimeout=6", "-o", "BatchMode=yes", sshHost, "bash -s"]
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

    // MARK: Live

    func refreshNow() {
        guard let url = URL(string: "http://\(httpHost):3737/api/now") else { return }
        var req = URLRequest(url: url); req.timeoutInterval = 3
        URLSession.shared.dataTask(with: req) { [weak self] data, _, _ in
            let info = data.flatMap { try? JSONDecoder().decode(NowInfo.self, from: $0) }
            DispatchQueue.main.async {
                guard let self else { return }
                if let info { self.now = info }
                else if self.now != nil { self.now = NowInfo(configured: true, up: false, model: self.now?.model) }
            }
        }.resume()
    }

    // MARK: Model toggle

    func toggleModel(_ serviceId: String, on: Bool) {
        modelStates[serviceId] = on
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let action = on ? "start" : "stop"
            _ = self.runSSHCmd("systemctl --user \(action) \(serviceId).service")
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.refreshStats() }
        }
    }

    private func runSSHCmd(_ command: String) -> Bool {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        proc.arguments = ["-o", "ConnectTimeout=6", "-o", "BatchMode=yes", sshHost, command]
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
        ("square.stack.3d.up",               "Services"),
        ("photo",                            "Images"),
    ]

    var body: some View {
        HStack(spacing: 2) {
            ForEach(tabs.indices, id: \.self) { i in
                Button(action: { active = i }) {
                    HStack(spacing: 6) {
                        Image(systemName: tabs[i].icon)
                            .font(.system(size: 13, weight: active == i ? .semibold : .regular))
                        Text(tabs[i].label)
                            .font(.system(size: 13, weight: active == i ? .semibold : .regular))
                    }
                    .foregroundColor(active == i ? Theme.green : Theme.textMuted)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .contentShape(Rectangle())
                    .background(
                        RoundedRectangle(cornerRadius: 8)
                            .fill(active == i ? Theme.green.opacity(0.10) : Color.clear)
                    )
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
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
    var bar: Double? = nil
    var barColor: Color = Theme.green
    var sub: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 11))
                    .foregroundColor(accent.opacity(dim ? 0.35 : 0.8))
                Text(label.uppercased())
                    .font(.system(size: 10, weight: .semibold))
                    .tracking(0.6)
                    .foregroundColor(Theme.textMuted)
            }
            HStack(alignment: .lastTextBaseline, spacing: 3) {
                Text(value)
                    .font(.system(size: 22, weight: .bold).monospacedDigit())
                    .foregroundColor(dim ? Theme.textMuted : Theme.textPrimary)
                    .lineLimit(1).minimumScaleFactor(0.6)
                    .layoutPriority(1)
                if !unit.isEmpty {
                    Text(unit)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(Theme.textMuted)
                        .lineLimit(1).fixedSize()
                }
            }
            if let bar {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.white.opacity(0.06))
                        Capsule().fill(barColor).frame(width: geo.size.width * bar)
                    }
                }
                .frame(height: 4)
            }
            if let sub {
                Text(sub)
                    .font(.system(size: 10).monospacedDigit())
                    .foregroundColor(Theme.textMuted)
                    .lineLimit(1).minimumScaleFactor(0.7)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 12).fill(Theme.surface))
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

    // "40 to 95 (1h)": min and max of a metric over the tracker's window.
    private func rangeSub(_ key: String, _ fmt: String) -> String? {
        guard let m = gpu?.metrics?[key], let lo = m.min, let hi = m.max else { return nil }
        return String(format: fmt, lo) + " to " + String(format: fmt, hi) + " (" + (gpu?.window ?? "1h") + ")"
    }

    var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .task {
                while !Task.isCancelled {
                    if store.panelVisible { store.refreshNow() }
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                }
            }
    }

    var content: some View {
            VStack(alignment: .leading, spacing: 14) {
                if let now = store.now, now.configured ?? false {
                    sectionLabel("LIVE")
                    LiveCard(now: now)
                }
                sectionLabel("GPU")
                HStack(spacing: 8) {
                    StatCard(icon: "cpu",            label: "Util",  value: gpu?.util  != nil ? "\(Int(gpu!.util!))" : "—",  unit: "%",  accent: Theme.green,  dim: gpu == nil, sub: rangeSub("util", "%.0f"))
                    StatCard(icon: "thermometer",    label: "Temp",  value: gpu?.temp  != nil ? "\(Int(gpu!.temp!))" : "—",  unit: "°C", accent: Theme.amber,  dim: gpu == nil, sub: rangeSub("temp", "%.0f"))
                    StatCard(icon: "bolt.fill",      label: "Power", value: gpu?.power != nil ? String(format: "%.0f", gpu!.power!) : "—", unit: "W", accent: Color(red: 0.55, green: 0.75, blue: 1.0), dim: gpu == nil, sub: rangeSub("power", "%.0f"))
                    StatCard(icon: "memorychip",     label: "Mem",   value: gpu?.memUsedGB != nil ? String(format: "%.0f", gpu!.memUsedGB!) : "—",
                             unit: "GB",
                             accent: memColor, dim: gpu?.memUsedGB == nil,
                             bar: gpu?.memUsedGB != nil ? memFraction : nil, barColor: memColor,
                             sub: rangeSub("memory", "%.0f"))
                }
                .fixedSize(horizontal: false, vertical: true)

                // Cooling: the hottest SoC zone and the fastest fan. Blank when the tracker predates these metrics.
                HStack(spacing: 8) {
                    StatCard(icon: "flame",          label: "SoC",   value: gpu?.socTemp != nil ? "\(Int(gpu!.socTemp!))" : "—", unit: "°C", accent: Theme.amber, dim: gpu?.socTemp == nil, sub: rangeSub("soc", "%.0f"))
                    StatCard(icon: "fan",            label: "Fan",   value: gpu?.fanRpm != nil ? String(format: "%.0f", gpu!.fanRpm!) : "—", unit: "RPM", accent: Color(red: 0.55, green: 0.75, blue: 1.0), dim: gpu?.fanRpm == nil, sub: rangeSub("fan", "%.0f"))
                    Color.clear.frame(maxWidth: .infinity)
                    Color.clear.frame(maxWidth: .infinity)
                }
                .fixedSize(horizontal: false, vertical: true)

                sectionLabel("TOKENS")
                HStack(spacing: 8) {
                    StatCard(icon: "sun.max",                      label: "Today",    value: fmtTokens(todayGen),                                unit: "",  accent: Theme.green,   dim: todayGen == 0)
                    StatCard(icon: "calendar",                     label: "7 days",   value: fmtTokens(gen7),                                    unit: "",  accent: Theme.amber,   dim: gen7 == 0)
                    StatCard(icon: "chart.line.uptrend.xyaxis",   label: "All",      value: fmtTokens(tokens?.totalGen ?? 0),                    unit: "",  accent: Color(red: 0.55, green: 0.75, blue: 1.0), dim: tokens == nil)
                    StatCard(icon: "bolt.horizontal",              label: "Cache",    value: tokens?.cacheHitRate != nil ? "\(tokens!.cacheHitRate!)" : "—", unit: "%", accent: Color(red: 0.80, green: 0.55, blue: 1.0), dim: tokens == nil)
                }
                .fixedSize(horizontal: false, vertical: true)

                if store.dashboardData == nil {
                    HStack {
                        Spacer()
                        if store.fetchingStats {
                            ProgressView().scaleEffect(0.7)
                        } else {
                            Text("No data yet")
                                .font(.system(size: 13))
                                .foregroundColor(Theme.textMuted)
                        }
                        Spacer()
                    }
                    .padding(.top, 12)
                }
            }
            .padding(16)
    }

    @ViewBuilder
    func sectionLabel(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11, weight: .bold))
            .tracking(1.0)
            .foregroundColor(Theme.textMuted.opacity(0.7))
            .padding(.top, 2)
    }
}

// MARK: - Tag pill

struct TagPill: View {
    let label: String
    let color: Color

    var body: some View {
        Text(label)
            .font(.system(size: 10, weight: .semibold))
            .foregroundColor(color)
            .padding(.horizontal, 7)
            .padding(.vertical, 2.5)
            .background(Capsule().fill(color.opacity(0.12)))
    }
}

func tagColor(for tag: String) -> Color {
    switch tag {
    case "FP8", "FP16", "BF16", "FP32", "GPTQ", "AWQ", "INT4", "NVFP4", "GGUF":
        return Color(red: 0.45, green: 0.65, blue: 1.0)
    case "Embed":    return Color(red: 0.55, green: 0.85, blue: 0.70)
    case "Rerank":   return Color(red: 0.80, green: 0.55, blue: 1.0)
    case "VLM":      return Color(red: 1.0, green: 0.65, blue: 0.45)
    case "LLM":      return Theme.green
    case "Code":     return Color(red: 1.0, green: 0.72, blue: 0.30)
    case "Math":     return Color(red: 0.90, green: 0.50, blue: 0.50)
    case "MoE":      return Color(red: 0.70, green: 0.80, blue: 0.45)
    case "Instruct": return Color(red: 0.65, green: 0.70, blue: 0.90)
    default:         return Theme.textMuted
    }
}

// MARK: - Memory warning

enum MemoryRisk {
    case ok
    case tight
    case over

    var color: Color {
        switch self {
        case .ok:    return Theme.green
        case .tight: return Theme.amber
        case .over:  return Theme.red
        }
    }
}

func memoryRisk(estimatedGB: Double, freeGB: Double) -> MemoryRisk {
    if estimatedGB <= 0 { return .ok }
    if estimatedGB > freeGB { return .over }
    if estimatedGB > freeGB * 0.85 { return .tight }
    return .ok
}

// MARK: - Models

struct LiveStat: View {
    let label: String
    let value: String
    var warn = false

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(value)
                .font(.system(size: 13, weight: .semibold).monospacedDigit())
                .foregroundColor(warn ? Theme.amber : Theme.textPrimary)
            Text(label)
                .font(.system(size: 10))
                .foregroundColor(Theme.textMuted)
        }
    }
}

// Usage per window: average throughput over the whole window, per-request
// decode speed and time to first token where history covers it, and volume.
struct ThroughputTable: View {
    let windows: [UsageWindow]

    var body: some View {
        VStack(spacing: 0) {
            row(["", "tok/s", "generated", "requests"], header: true)
            ForEach(windows) { w in
                Rectangle().fill(Theme.divider).frame(height: 0.5)
                row([
                    w.label,
                    fmtRate(w.avgGenTokS),
                    fmtTokens(w.genTokens),
                    fmtTokens(w.requests),
                ], header: false)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 12).fill(Theme.surface))
    }

    private func row(_ cells: [String], header: Bool) -> some View {
        HStack(spacing: 0) {
            ForEach(Array(cells.enumerated()), id: \.offset) { i, c in
                Text(c)
                    .font(header ? .system(size: 10, weight: .medium)
                                 : .system(size: 12, weight: i == 0 ? .semibold : .regular).monospacedDigit())
                    .foregroundColor(header || i == 0 ? Theme.textMuted : Theme.textPrimary)
                    .frame(width: i == 0 ? 34 : nil, alignment: .leading)
                    .frame(maxWidth: i == 0 ? nil : .infinity, alignment: .trailing)
            }
        }
        .padding(.vertical, 6)
    }
}

struct ClientRow: View {
    let client: ClientUsage

    private var lastSeen: String {
        let s = client.lastSeenAgo
        if s < 120 { return "active now" }
        if s < 3_600 { return "\(s / 60)m ago" }
        if s < 86_400 { return "\(s / 3_600)h ago" }
        return "\(s / 86_400)d ago"
    }

    var body: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(client.lastSeenAgo < 120 ? Theme.green : Theme.textMuted.opacity(0.4))
                .frame(width: 7, height: 7)
            VStack(alignment: .leading, spacing: 1) {
                Text(client.name)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(Theme.textPrimary)
                    .lineLimit(1)
                Text("\(client.userAgent) · \(lastSeen)")
                    .font(.system(size: 10))
                    .foregroundColor(Theme.textMuted)
                    .lineLimit(1)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 1) {
                Text("\(fmtTokens(client.genTokens)) gen")
                    .font(.system(size: 12).monospacedDigit())
                    .foregroundColor(Theme.textPrimary)
                Text("\(fmtTokens(client.requests)) req")
                    .font(.system(size: 10).monospacedDigit())
                    .foregroundColor(Theme.textMuted)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }
}

struct ServiceRow: View {
    let svc: Service
    let store: Store
    @State private var hovered = false

    var body: some View {
        Button(action: { if svc.openable { store.open(svc) } }) {
            HStack(spacing: 10) {
                Image(systemName: iconName(for: svc))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(groupColor(svc.group).opacity(0.85))
                    .frame(width: 18)
                Text(svc.service)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(Theme.textPrimary)
                    .lineLimit(1)
                Spacer()
                Text(verbatim: ":\(svc.port)")
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundColor(Theme.textMuted)
                Image(systemName: "arrow.up.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(Theme.textMuted.opacity(svc.openable ? (hovered ? 1 : 0.6) : 0))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 8).fill(hovered && svc.openable ? Theme.rowHover : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .contextMenu {
            if svc.openable {
                Button("Open in Browser") { store.open(svc) }
                Button("Copy URL") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString("http://\(store.httpHost):\(svc.port)\(svc.path)", forType: .string)
                }
            }
            Button(String("Copy :\(svc.port)")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString("\(svc.port)", forType: .string)
            }
        }
    }
}

// MARK: - PanelView

struct PanelView: View {
    @ObservedObject var store: Store
    @ObservedObject var images: ImageStore
    @State private var activeTab: Int

    init(store: Store, images: ImageStore, initialTab: Int = 0) {
        self.store = store
        self.images = images
        _activeTab = State(initialValue: initialTab)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            TopTabBar(active: $activeTab)
            Rectangle().fill(Theme.divider).frame(height: 0.5)

            Group {
                switch activeTab {
                case 0: DashboardView(store: store)
                case 1: ModelsView(store: store, images: images)
                case 2: ServicesView(store: store)
                default: ImagesView(images: images)
                }
            }
            .frame(height: 420)
            .clipped()

            Rectangle().fill(Theme.divider).frame(height: 0.5)
            footer
        }
        .frame(width: 460)
        .background(Theme.panel)
    }

    var header: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 10)
                    .fill(Theme.green.opacity(0.12))
                    .frame(width: 36, height: 36)
                Image(systemName: "bolt.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(Theme.green)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text("Spark Monitor")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundColor(Theme.textPrimary)
                Text(store.sshHost)
                    .font(.system(size: 12))
                    .foregroundColor(Theme.textMuted)
            }
            Spacer()
            HStack(spacing: 5) {
                Circle()
                    .fill(store.reachable ? Theme.green : Theme.red)
                    .frame(width: 7, height: 7)
                Text(store.reachable ? "Online" : "Offline")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(store.reachable ? Theme.green : Theme.red)
            }
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(Capsule().fill((store.reachable ? Theme.green : Theme.red).opacity(0.10)))
        }
        .padding(.horizontal, 18).padding(.vertical, 14)
    }

    var footer: some View {
        HStack(spacing: 14) {
            Text(stamp)
                .font(.system(size: 12))
                .foregroundColor(Theme.textMuted)
            if !store.services.isEmpty {
                Text("·")
                    .foregroundColor(Theme.divider)
                Text("\(store.services.count) services")
                    .font(.system(size: 12))
                    .foregroundColor(Theme.textMuted)
            }
            Spacer()
            if store.fetching || store.fetchingStats {
                ProgressView().scaleEffect(0.6).frame(width: 22, height: 18)
            } else {
                Button(action: { store.refresh(); store.refreshStats() }) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 13))
                }.buttonStyle(.plain).foregroundColor(Theme.textMuted)
            }
            Button(action: { NSApp.terminate(nil) }) {
                Image(systemName: "power")
                    .font(.system(size: 13))
            }.buttonStyle(.plain).foregroundColor(Theme.textMuted)
        }
        .padding(.horizontal, 18).padding(.vertical, 11)
    }

    var stamp: String {
        guard let d = store.lastUpdate else { return "Updating…" }
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss"
        return "Updated \(f.string(from: d))"
    }
}

// MARK: - App

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let popover = NSPopover()
    let store = Store()
    let images = ImageStore()
    var timer: Timer?
    var eventMonitor: Any?
    var cancellable: AnyCancellable?
    let pollSecs = Double(ProcessInfo.processInfo.environment["SPARK_POLL_SECS"] ?? "") ?? 15

    func makeMenuBarIcon(online: Bool) -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let img = NSImage(size: size, flipped: false) { rect in
            NSColor.black.setFill()

            let body = NSBezierPath(roundedRect: NSRect(x: 2, y: 4, width: 14, height: 10), xRadius: 2.5, yRadius: 2.5)
            body.fill()

            let leg1 = NSBezierPath(rect: NSRect(x: 5, y: 2, width: 1.5, height: 2))
            let leg2 = NSBezierPath(rect: NSRect(x: 11.5, y: 2, width: 1.5, height: 2))
            leg1.fill(); leg2.fill()

            let pin1 = NSBezierPath(rect: NSRect(x: 0, y: 10, width: 2, height: 1.5))
            let pin2 = NSBezierPath(rect: NSRect(x: 0, y: 7, width: 2, height: 1.5))
            let pin3 = NSBezierPath(rect: NSRect(x: 16, y: 10, width: 2, height: 1.5))
            let pin4 = NSBezierPath(rect: NSRect(x: 16, y: 7, width: 2, height: 1.5))
            pin1.fill(); pin2.fill(); pin3.fill(); pin4.fill()

            if online {
                if let ctx = NSGraphicsContext.current?.cgContext {
                    ctx.setBlendMode(.clear)
                    ctx.fillEllipse(in: NSRect(x: 10.5, y: 6.5, width: 4, height: 4))
                    ctx.setBlendMode(.normal)
                }
            }

            return true
        }
        img.isTemplate = true
        return img
    }

    func applicationDidFinishLaunching(_ note: Notification) {
        let hosting = NSHostingController(rootView: PanelView(store: store, images: images))
        hosting.sizingOptions = [.preferredContentSize]
        popover.contentViewController = hosting
        popover.behavior = .applicationDefined
        popover.appearance = NSAppearance(named: .darkAqua)

        if let button = statusItem.button {
            button.image = makeMenuBarIcon(online: false)
            button.action = #selector(togglePopover(_:))
            button.target = self
        }

        cancellable = store.$reachable.receive(on: RunLoop.main).sink { [weak self] reachable in
            guard let self else { return }
            self.statusItem.button?.image = self.makeMenuBarIcon(online: reachable)
        }

        store.refresh()
        store.refreshStats()
        if let out = ProcessInfo.processInfo.environment["SPARK_SNAPSHOT"] { snapshot(to: out); return }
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
            store.panelVisible = true
            store.refreshNow()
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            NSApp.activate(ignoringOtherApps: true)
            eventMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
                self?.closePopover()
            }
        }
    }

    // Debug aid: SPARK_SNAPSHOT=/path.png renders the whole panel on one tab (SPARK_SNAPSHOT_TAB =
    // dashboard, models, services or images; default models) once the scans have answered, writes it
    // as a PNG and quits. It draws through an offscreen window, so switches render as real controls.
    private func snapshot(to path: String) {
        let tabs = ["dashboard": 0, "models": 1, "services": 2, "images": 3]
        let tab = tabs[ProcessInfo.processInfo.environment["SPARK_SNAPSHOT_TAB"] ?? "models"] ?? 1
        store.panelVisible = true
        store.refreshNow()
        Task { await images.refreshModels(); await images.refreshStats() }
        Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] t in
            MainActor.assumeIsolated {
            guard let self, self.store.dashboardData != nil, !self.store.services.isEmpty,
                  self.store.now != nil, !self.images.models.isEmpty else { return }
            t.invalidate()
            let hosting = NSHostingView(rootView: PanelView(store: self.store, images: self.images, initialTab: tab)
                .environment(\.colorScheme, .dark))
            let size = hosting.fittingSize
            let window = NSWindow(contentRect: NSRect(origin: CGPoint(x: -10000, y: -10000), size: size),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: .darkAqua)
            window.contentView = hosting
            // A key window, or tinted switches draw in their inactive grey.
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                hosting.layoutSubtreeIfNeeded()
                if let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) {
                    hosting.cacheDisplay(in: hosting.bounds, to: rep)
                    if let png = rep.representation(using: .png, properties: [:]) {
                        try? png.write(to: URL(fileURLWithPath: path))
                    }
                }
                NSApp.terminate(nil)
            }
            }
        }
    }

    func closePopover() {
        store.panelVisible = false
        popover.performClose(nil)
        if let monitor = eventMonitor {
            NSEvent.removeMonitor(monitor)
            eventMonitor = nil
        }
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = MainActor.assumeIsolated { AppDelegate() }
app.delegate = delegate
app.run()
