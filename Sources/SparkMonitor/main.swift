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
litellm_s=$(systemctl --user is-active litellm.service 2>/dev/null); [ -z "$litellm_s" ] && litellm_s=inactive
# Model servers running right now, however they were started. One sample of each vLLM's token
# counter a minute is kept in ~/.cache/spark-monitor to work out its speed.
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
running=[]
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
  running.append(entry)
running.sort(key=lambda x:x["port"])
print(json.dumps({"running":running}))
' 2>/dev/null)
[ -z "$fleet" ] && fleet='{"running":[]}'
# Unified memory: totals, and how much each model process holds.
host=$(python3 -c '
import json,os,re,subprocess
def sh(*a):
  try: return subprocess.run(a,capture_output=True,text=True,timeout=5,stdin=subprocess.DEVNULL).stdout
  except Exception: return ""
def rd(p):
  try: return open(p).read()
  except Exception: return ""
mem={k:int(v)/1048576 for k,v in re.findall(r"^(\w+):\s+(\d+) kB",rd("/proc/meminfo"),re.M)}
v=os.statvfs("/"); disk=100*v.f_bavail/max(v.f_blocks,1)
names={}
for l in sh("docker","ps","--no-trunc","--format","{{.ID}}\t{{.Names}}").splitlines():
  p=l.split("\t")
  if len(p)==2: names[p[0]]=p[1]
procs={}
for l in sh("nvidia-smi","--query-compute-apps=pid,process_name,used_memory","--format=csv,noheader,nounits").splitlines():
  p=[x.strip() for x in l.split(",")]
  if len(p)!=3 or not p[2].isdigit(): continue
  d=re.search(r"docker[-/]([0-9a-f]{64})",rd("/proc/"+p[0]+"/cgroup"))
  n=names.get(d.group(1)) if d else None
  n=n or os.path.basename(p[1]); procs[n]=procs.get(n,0)+int(p[2])/1024
print(json.dumps({"memTotalGB":mem.get("MemTotal"),"memAvailGB":mem.get("MemAvailable"),"diskFreePct":disk,
  "gpuProcs":[{"name":k,"gb":v} for k,v in sorted(procs.items(),key=lambda x:-x[1])]}))
' 2>/dev/null)
[ -z "$host" ] && host='null'
printf '{"host":%s,"gpu":%s,"stats":%s,"daily":%s,"litellm":"%s","fleet":%s}' \
  "$host" "$gpu" "$stats" "$daily" "$litellm_s" "$fleet"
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
    let currentAt: String?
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

// Unified memory on the host, and how much each GPU process holds (container name when it runs in one).
struct HostInfo: Codable {
    let memTotalGB: Double?
    let memAvailGB: Double?
    let diskFreePct: Double?
    let gpuProcs: [GPUProc]?
}

struct GPUProc: Codable { let name: String; let gb: Double }

struct DashStats: Codable {
    let host: HostInfo?
    let gpu: GPUInfo?
    let stats: TokenStats?
    let daily: DailyData?
    let litellm: String?
    let fleet: Fleet?
}

struct Fleet: Codable {
    let running: [RunningModel]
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
    @Published var trends: [String: Trends] = [:]   // by window, "24h" or "7d"
    @Published var trendWindow = "24h"
    @Published var trendsFailed = false
    // Scans in a row with long waits; one slow prompt is not worth an alert.
    private var slowScans = 0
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
                    self.slowScans = (self.recentWait ?? 0) >= 10 ? self.slowScans + 1 : 0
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

    func refreshTrends() {
        let window = trendWindow
        guard let url = URL(string: "http://\(httpHost):3737/api/trends?window=\(window)") else { return }
        var req = URLRequest(url: url); req.timeoutInterval = 5
        URLSession.shared.dataTask(with: req) { [weak self] data, _, _ in
            let t = data.flatMap { try? JSONDecoder().decode(Trends.self, from: $0) }
            DispatchQueue.main.async {
                guard let self else { return }
                if let t { self.trends[window] = t }
                self.trendsFailed = t == nil
            }
        }.resume()
    }

    // MARK: Alerts

    func server(on main: ImageModelInfo?) -> RunningModel? {
        dashboardData?.fleet?.running.first { $0.port == main?.port ?? 8889 }
    }

    // The last minute's average wait. The monitor keeps the last value while idle, so old ones don't count.
    private var recentWait: Double? {
        guard let m = dashboardData?.gpu?.metrics?["ttft"], let at = m.currentAt else { return nil }
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let d = f.date(from: at), Date().timeIntervalSince(d) < 120 else { return nil }
        return m.current
    }

    func alerts(main: ImageModelInfo?, switching: Bool) -> [SparkAlert] {
        // The header already says when the DGX is offline, and everything here would be out of date.
        guard reachable, let data = dashboardData else { return [] }
        var i = AlertInput()
        let server = server(on: main)
        if let main, !switching {
            i.mainState = main.state
            i.mainLabel = main.label
            if let server, main.state != "on", main.state != "loading", server.container != main.id {
                i.standIn = server.container.isEmpty ? server.name : server.container
            }
            i.serverStuck = server.map { !$0.healthy && $0.uptime >= 1200 } ?? false
        }
        i.routerOff = modelStates["litellm"] == false
        i.gpuTemp = data.gpu?.temp
        i.memFreeGB = data.host?.memAvailGB
        i.diskFreePct = data.host?.diskFreePct
        i.slowWait = slowScans >= 4 ? recentWait : nil
        return sparkAlerts(i)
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
        ("chart.bar.xaxis",                  "Metrics"),
        ("switch.2",                         "Control"),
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
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 12).fill(Theme.surface))
    }
}

struct DashboardView: View {
    @ObservedObject var store: Store
    var alerts: [SparkAlert] = []
    var openControl: () -> Void = {}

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
                AlertLine(alerts: alerts, openControl: openControl)
                if let now = store.now, now.configured ?? false {
                    sectionLabel("LIVE")
                    LiveCard(now: now)
                }
                sectionLabel("GPU")
                HStack(spacing: 8) {
                    StatCard(icon: "cpu",            label: "Util",  value: gpu?.util  != nil ? "\(Int(gpu!.util!))" : "—",  unit: "%",  accent: Theme.green,  dim: gpu == nil)
                    StatCard(icon: "thermometer",    label: "Temp",  value: gpu?.temp  != nil ? "\(Int(gpu!.temp!))" : "—",  unit: "°C", accent: Theme.amber,  dim: gpu == nil)
                    StatCard(icon: "bolt.fill",      label: "Power", value: gpu?.power != nil ? String(format: "%.0f", gpu!.power!) : "—", unit: "W", accent: Color(red: 0.55, green: 0.75, blue: 1.0), dim: gpu == nil)
                    StatCard(icon: "memorychip",     label: "Mem",   value: gpu?.memUsedGB != nil ? String(format: "%.0f", gpu!.memUsedGB!) : "—",
                             unit: "GB",
                             accent: memColor, dim: gpu?.memUsedGB == nil,
                             bar: gpu?.memUsedGB != nil ? memFraction : nil, barColor: memColor)
                }
                .fixedSize(horizontal: false, vertical: true)

                // Cooling: the hottest SoC zone and the fastest fan. Blank when the tracker predates these metrics.
                HStack(spacing: 8) {
                    StatCard(icon: "flame",          label: "SoC",   value: gpu?.socTemp != nil ? "\(Int(gpu!.socTemp!))" : "—", unit: "°C", accent: Theme.amber, dim: gpu?.socTemp == nil)
                    StatCard(icon: "fan",            label: "Fan",   value: gpu?.fanRpm != nil ? String(format: "%.0f", gpu!.fanRpm!) : "—", unit: "RPM", accent: Color(red: 0.55, green: 0.75, blue: 1.0), dim: gpu?.fanRpm == nil)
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

    private var alerts: [SparkAlert] {
        if let test = ProcessInfo.processInfo.environment["SPARK_SNAPSHOT_ALERT"] {
            return [SparkAlert(text: test, opensControl: true)]
        }
        return store.alerts(main: images.main, switching: images.switching || images.busy != nil)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            TopTabBar(active: $activeTab)
            Rectangle().fill(Theme.divider).frame(height: 0.5)

            Group {
                switch activeTab {
                case 0: DashboardView(store: store, alerts: alerts, openControl: { activeTab = 2 })
                case 1: MetricsView(store: store)
                default: ControlView(store: store, images: images)
                }
            }
            .frame(height: activeTab == 0 && !alerts.isEmpty ? 468 : 420)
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
    private var shownIcon: (online: Bool, alert: Bool)?
    let pollSecs = Double(ProcessInfo.processInfo.environment["SPARK_POLL_SECS"] ?? "") ?? 15

    func makeMenuBarIcon(online: Bool, alert: Bool = false) -> NSImage {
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

            if alert, let ctx = NSGraphicsContext.current?.cgContext {
                // An exclamation mark cut out of the chip.
                ctx.setBlendMode(.clear)
                ctx.fill(NSRect(x: 8, y: 8.5, width: 2, height: 4.5))
                ctx.fill(NSRect(x: 8, y: 5.5, width: 2, height: 2))
                ctx.setBlendMode(.normal)
            } else if online {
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

        // objectWillChange fires before the new values land, so wait a moment and read them then.
        cancellable = store.objectWillChange.merge(with: images.objectWillChange)
            .debounce(for: .milliseconds(200), scheduler: RunLoop.main)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.updateIcon() } }

        store.refresh()
        store.refreshStats()
        Task { await images.refreshModels() }
        if let out = ProcessInfo.processInfo.environment["SPARK_SNAPSHOT"] { snapshot(to: out); return }
        timer = Timer.scheduledTimer(withTimeInterval: pollSecs, repeats: true) { [weak self] _ in
            self?.store.refresh()
            self?.store.refreshStats()
            Task { @MainActor in await self?.images.refreshModels() }
        }
    }

    private func updateIcon() {
        let alerts = store.alerts(main: images.main, switching: images.switching || images.busy != nil)
        guard shownIcon == nil || shownIcon! != (store.reachable, !alerts.isEmpty) else { return }
        shownIcon = (store.reachable, !alerts.isEmpty)
        statusItem.button?.image = makeMenuBarIcon(online: store.reachable, alert: !alerts.isEmpty)
        statusItem.button?.contentTintColor = alerts.isEmpty ? nil : .systemOrange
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
            store.refreshTrends()
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            NSApp.activate(ignoringOtherApps: true)
            eventMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
                self?.closePopover()
            }
        }
    }

    // Debug aid: SPARK_SNAPSHOT=/path.png renders the whole panel on one tab (SPARK_SNAPSHOT_TAB =
    // dashboard, metrics or control; default dashboard) once the scans have answered, writes it
    // as a PNG and quits. It draws through an offscreen window, so switches render as real controls.
    private func snapshot(to path: String) {
        let tabs = ["dashboard": 0, "metrics": 1, "control": 2]
        let tab = tabs[ProcessInfo.processInfo.environment["SPARK_SNAPSHOT_TAB"] ?? "dashboard"] ?? 0
        store.panelVisible = true
        store.refreshNow()
        store.trendWindow = ProcessInfo.processInfo.environment["SPARK_SNAPSHOT_WINDOW"] ?? "24h"
        store.refreshTrends()
        Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] t in
            MainActor.assumeIsolated {
            guard let self, self.store.dashboardData != nil, !self.store.services.isEmpty,
                  self.store.now != nil, !self.images.models.isEmpty, !self.store.trends.isEmpty else { return }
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
