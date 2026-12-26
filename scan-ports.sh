#!/usr/bin/env bash
# Auto-scanner for SparkMonitor. The app pipes this over SSH:
#   ssh host bash -s < scan-ports.sh
# Discovers listening TCP ports, fingerprints each HTTP service by its
# HTML title or a known API endpoint, and prints JSON.
#
# Output shape, one object per service:
#   {"port":int,"service":str,"group":str,"notes":str,"up":bool,"cmd":str,"path":str}
#   group: ui | inference | data | mcp | orchestration | tools | service
#   path:  "/" when HTTP was detected and reachable, else ""

PROBE_TIMEOUT="${SPARK_PROBE_TIMEOUT:-1.5}"

json_escape() { printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'; }

# Listening TCP ports, one row per port: port|process|net|pid|tailscale.
# A port can have several listeners (e.g. Tailscale Serve on the tailnet IP in
# front of an app on 127.0.0.1), so merge them: the first listener that ss can
# attribute supplies process and PID, net=1 if any listener is off-loopback,
# tailscale=1 if one is bound to the tailscale interface.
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

# Build docker port→container map (runs once, synchronously before HTTP probes).
# Tab-separated: port, container name, compose project, compose service.
# A compose project named after a generic directory ("docker", "compose") is
# replaced by the parent of the compose working dir (e.g. dify/docker -> dify).
if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
  # Explicit host port bindings from docker ps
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
  # Host-network containers: find --port N in their command
  docker ps --filter "network=host" --format '{{.Names}}' 2>/dev/null | \
    while read -r cname; do
      cmd=$(docker inspect --format '{{join .Config.Cmd " "}}' "$cname" 2>/dev/null)
      port=$(printf '%s' "$cmd" | grep -oE -- '--port [0-9]+' | grep -oE '[0-9]+$' | head -1)
      [ -n "$port" ] && printf '%s\t%s\t\t\n' "$port" "$cname"
    done >> "$tmp/docker_ports"
fi

# Format a docker container into a human label. Args: name, compose project,
# compose service.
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
  # Strip the compose replica suffix (-1) before title-casing
  printf '%s' "$n" | sed 's/-[0-9]*$//' | tr '-' ' ' | \
    awk '{for(i=1;i<=NF;i++){$i=toupper(substr($i,1,1)) substr($i,2)}; print}'
}

# Walk up the process cwd, skipping generic directory names, to find the
# project root.
name_from_cwd() {
  local d; d=$(cat "$tmp/${1}.cwd" 2>/dev/null)
  while [ -n "$d" ] && [ "$d" != "/" ]; do
    local b; b=$(basename "$d"); d=$(dirname "$d")
    case "$b" in ''|.|src|dist|lib|app|server|backend|frontend|services|ui|bin|build|workspaces) ;;
      *) printf '%s' "$b" && return;;
    esac
  done
}

# Derive a name from /proc/PID/cmdline when HTTP fingerprinting fails.
name_from_cmdline() {
  local cl; cl=$(cat "$tmp/${1}.cmdline" 2>/dev/null) || return
  [ -z "$cl" ] && return
  # Model servers: engine plus --served-model-name alias
  local engine=""
  case "$cl" in *"vllm serve"*) engine="vLLM";; *sglang*) engine="SGLang";; *llama-server*) engine="llama.cpp";; esac
  if [ -n "$engine" ]; then
    local m; m=$(printf '%s' "$cl" | grep -oE -- '--served-model-name[ =][^ ]+' | sed 's/^--served-model-name[ =]//' | head -1)
    [ -n "$m" ] && printf '%s · %s' "$engine" "$m" || printf '%s' "$engine"
    return
  fi
  printf '%s' "$cl" | grep -q 'litellm'  && printf 'LiteLLM'  && return
  printf '%s' "$cl" | grep -q 'jupyter'  && printf 'Jupyter'  && return
  # Node/TS apps: directory of the main script, or cwd if script is in src/dist/etc
  if printf '%s' "$cl" | grep -qE '(^| )(node|/usr/bin/node) '; then
    local script; script=$(printf '%s' "$cl" | tr ' ' '\n' | grep -E '\.(mjs|cjs|js|ts)$' | grep -v node_modules | head -1)
    if [ -n "$script" ]; then
      local dir; dir=$(basename "$(dirname "$script")")
      case "$dir" in .|bin|src|dist|lib|app|scripts) ;; *) printf '%s' "$dir" && return;; esac
    fi
    name_from_cwd "$1"
    return
  fi
  # Python apps: a distinctively named executable or script, else the cwd.
  # Skips flags, flag values (digits, IPs), module specs (pkg.mod:app), and
  # generic names like uvicorn/gunicorn/app/main.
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

# Pre-write net files, cmdlines and systemd unit names before parallel probing.
# ss only attributes sockets owned by this user; for root and container
# processes (e.g. a vLLM in docker on the host network) fall back to the
# process whose arguments say --port N.
ps -eo pid=,args= 2>/dev/null > "$tmp/ps"
while IFS='|' read -r port cmd net pid ts; do
  printf '%s' "$net" > "$tmp/${port}.net"
  [ "$ts" = 1 ] && : > "$tmp/${port}.ts"
  [ -z "$pid" ] && pid=$(awk -v p="$port" '$0 ~ ("--port[ =]" p "( |$)") { print $1; exit }' "$tmp/ps")
  if [ -n "$pid" ]; then
    tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null > "$tmp/${port}.cmdline"
    readlink "/proc/$pid/cwd" 2>/dev/null > "$tmp/${port}.cwd"
    # Owning systemd unit's Description, minus any "(port …)" aside.
    cg=$(cat "/proc/$pid/cgroup" 2>/dev/null)
    unit=$(printf '%s' "$cg" | grep -oE '[^/]+\.service' | grep -v '^user@' | tail -1)
    if [ -n "$unit" ]; then
      case "$cg" in *user@*) scope=--user;; *) scope=--system;; esac
      desc=$(systemctl "$scope" show -p Description --value "$unit" 2>/dev/null | sed 's/ *(.*)$//')
      [ -n "$desc" ] && [ "$desc" != "$unit" ] && printf '%s' "$desc" > "$tmp/${port}.unit"
    fi
  fi
done <<< "$rows"

# Bearer token for authenticated API probes (LiteLLM rejects and error-logs
# unauthenticated /v1/models hits). SPARK_API_KEY wins; otherwise pick up the
# LiteLLM master key if this host has one.
if [ -z "$SPARK_API_KEY" ] && [ -r "$HOME/Developer/DGX/dgx-fleet/services/litellm/.env" ]; then
  SPARK_API_KEY=$(. "$HOME/Developer/DGX/dgx-fleet/services/litellm/.env" 2>/dev/null; printf '%s' "$LITELLM_MASTER_KEY")
fi

# Parallel HTTP probes: root body, /v1/models, /api/tags.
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
      models=$(curl -s -m 1 ${SPARK_API_KEY:+-H "Authorization: Bearer $SPARK_API_KEY"} "http://127.0.0.1:$port/v1/models" 2>/dev/null)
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
  # Agent runtimes (OpenHands and friends) belong on the Agents tab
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

  # 1. Docker container name (handles containers with no ss process info)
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

  # 1b. A model server's own command line beats its container name, and works
  # when its API needs a key (so /v1/models below answers 401).
  case "$cmdline" in
    *"vllm serve"*|*sglang*|*llama-server*)
      name=$(name_from_cmdline "$port"); group="inference"; model_server=1;;
  esac

  # 2. HTTP fingerprinting (overrides docker name if more specific)
  if [ "$http" = 1 ] && [ "$model_server" = 0 ]; then
    if [ -f "$tmp/${port}.vllm" ]; then
      # Something OpenAI-compatible. Only call it vLLM when the process is
      # unknown; a known process (a router or proxy) is named by step 3.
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
        # The same title on a second port is usually a reverse proxy or an
        # internal helper behind one: prefer the process's own name.
        if grep -qxF "$name" "$tmp/titles_seen" 2>/dev/null; then
          cl_name=$(name_from_cmdline "$port")
          [ -n "$cl_name" ] && name="$cl_name"
        else
          printf '%s\n' "$name" >> "$tmp/titles_seen"
        fi
      fi
    fi
    # Any HTTP service that isn't a pure API (vLLM/Ollama) gets a clickable path,
    # whether it was named via docker, title match, or fallback.
    if ! [ -f "$tmp/${port}.vllm" ] && ! [ -f "$tmp/${port}.ollama" ]; then
      path="/"
    fi
    [ "$network" = 0 ] && path=""
  fi

  # 3. The owning systemd unit's description, then the cmdline (for non-HTTP
  # services or unnamed node apps)
  # A unit listening on several ports keeps its description on the first one.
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

  # 4. Well-known ports whose daemons run as root (no ss process info)
  if [ -z "$name" ]; then
    case "$port" in
      3350) name="xrdp · sesman";;
      3389) name="xrdp · RDP";;
      5900|5901) name="VNC";;
    esac
  fi
  # Listener only on the tailnet with no local process: Tailscale Serve/Funnel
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
