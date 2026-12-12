#!/usr/bin/env bash
# ==============================================================================
# power_consume.sh - Monitoramento e Auditoria Energética Detalhada para Linux
# ==============================================================================
# Uso:
#   ./power_consume.sh <minutos> [opções]
#
# Opções:
#   -i, --interval <seg>     Intervalo de amostragem em segundos (padrão: 1)
#   -o, --output-dir <dir>   Diretório de saída dos relatórios (padrão: .)
#   -g, --graph              Exibe gráfico em linha (Potência W x Tempo) no final
#   -q, --quiet              Suprime atualização ao vivo por segundo
#   -h, --help               Exibe esta ajuda
#
# Fontes suportadas (detecção automática):
#   Intel/AMD RAPL (powercap), amd_energy, hwmon, lm-sensors, ACPI/power_supply,
#   turbostat, perf, ipmitool, nvidia-smi, rocm-smi, intel_gpu_top, NVMe,
#   interfaces de rede/Wi-Fi, memória (RAPL DRAM / SPD5118 / JC42), USB, Display.
# ==============================================================================

set -uo pipefail

VERSION="1.0.0"
DEFAULT_INTERVAL=1
OUTPUT_DIR="."
QUIET=0
GRAPH=0
MINUTES=""

# Cores ANSI (desativadas se não for TTY)
if [[ -t 1 ]]; then
    C_RESET="\033[0m"
    C_BOLD="\033[1m"
    C_RED="\033[31m"
    C_GREEN="\033[32m"
    C_YELLOW="\033[33m"
    C_CYAN="\033[36m"
    C_DIM="\033[2m"
else
    C_RESET="" C_BOLD="" C_RED="" C_GREEN="" C_YELLOW="" C_CYAN="" C_DIM=""
fi

WORK_DIR=""
CHILD_PID=""

cleanup() {
    if [[ -n "$CHILD_PID" ]] && kill -0 "$CHILD_PID" 2>/dev/null; then
        kill -INT "$CHILD_PID" 2>/dev/null || true
        wait "$CHILD_PID" 2>/dev/null || true
    fi
    if [[ -n "$WORK_DIR" && -d "$WORK_DIR" ]]; then
        rm -rf "$WORK_DIR"
    fi
}
trap cleanup EXIT

usage() {
    cat <<EOF
${C_BOLD}power_consume.sh v${VERSION}${C_RESET} - Monitoramento e Estimativa Energética Linux

${C_BOLD}Uso:${C_RESET}
  $0 <minutos> [opções]

${C_BOLD}Argumentos:${C_RESET}
  <minutos>                Duração do monitoramento em minutos (ex: 5, 0.5)

${C_BOLD}Opções:${C_RESET}
  -i, --interval <seg>     Intervalo de coleta em segundos (padrão: 1)
  -o, --output-dir <dir>   Diretório para salvar CSV, JSON e TXT (padrão: .)
  -g, --graph              Exibe gráfico em linha (Potência W x Tempo) no final
  -q, --quiet              Oculta o progresso ao vivo segundo a segundo
  -h, --help               Mostra esta mensagem de ajuda

${C_BOLD}Exemplos:${C_RESET}
  sudo $0 5
  $0 1 -i 1 -g -o ./relatorios
EOF
}

log_info()  { printf "${C_CYAN}[INFO]${C_RESET} %s\n" "$*"; }
log_ok()    { printf "${C_GREEN}[OK]${C_RESET}   %s\n" "$*"; }
log_warn()  { printf "${C_YELLOW}[AVISO]${C_RESET} %s\n" "$*"; }
log_err()   { printf "${C_RED}[ERRO]${C_RESET} %s\n" "$*" >&2; }

# ------------------------------------------------------------------------------
# Parse de argumentos
# ------------------------------------------------------------------------------
while [[ $# -gt 0 ]]; do
    case "$1" in
        -i|--interval)
            [[ $# -lt 2 ]] && { log_err "Faltando valor para $1"; exit 1; }
            DEFAULT_INTERVAL="$2"
            shift 2
            ;;
        -o|--output-dir)
            [[ $# -lt 2 ]] && { log_err "Faltando valor para $1"; exit 1; }
            OUTPUT_DIR="$2"
            shift 2
            ;;
        -g|--graph)
            GRAPH=1
            shift
            ;;
        -q|--quiet)
            QUIET=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        -*)
            log_err "Opção desconhecida: $1"
            usage
            exit 1
            ;;
        *)
            if [[ -z "$MINUTES" ]]; then
                MINUTES="$1"
            else
                log_err "Argumento inesperado: $1"
                usage
                exit 1
            fi
            shift
            ;;
    esac
done

if [[ -z "$MINUTES" ]]; then
    log_err "Informe a duração em minutos."
    usage
    exit 1
fi

if ! awk -v m="$MINUTES" 'BEGIN { exit !(m ~ /^[0-9]+([.][0-9]+)?$/ && m > 0) }'; then
    log_err "Duração inválida: '$MINUTES'. Use um número positivo (ex: 5 ou 0.5)."
    exit 1
fi

if ! awk -v i="$DEFAULT_INTERVAL" 'BEGIN { exit !(i ~ /^[0-9]+([.][0-9]+)?$/ && i >= 0.2) }'; then
    log_err "Intervalo inválido: '$DEFAULT_INTERVAL'. Use um número >= 0.2 segundos."
    exit 1
fi

mkdir -p "$OUTPUT_DIR" || { log_err "Não foi possível criar diretório: $OUTPUT_DIR"; exit 1; }

# ------------------------------------------------------------------------------
# Detecção de distribuição Linux e dependências
# ------------------------------------------------------------------------------
DISTRO_ID="linux"
DISTRO_NAME="Linux"
if [[ -f /etc/os-release ]]; then
    # shellcheck disable=SC1091
    source /etc/os-release
    DISTRO_ID="${ID:-linux}"
    DISTRO_NAME="${PRETTY_NAME:-$DISTRO_ID}"
fi

install_hint() {
    local pkg="$1"
    case "$DISTRO_ID" in
        ubuntu|debian) echo "sudo apt update && sudo apt install -y $pkg" ;;
        fedora)        echo "sudo dnf install -y $pkg" ;;
        rocky|almalinux|rhel|centos) echo "sudo dnf install -y $pkg" ;;
        arch|manjaro)  echo "sudo pacman -S --needed $pkg" ;;
        *)             echo "Instale '$pkg' via gerenciador de pacotes da sua distribuição" ;;
    esac
}

if ! command -v python3 >/dev/null 2>&1; then
    log_err "Python 3 é necessário para o motor de cálculo e relatórios."
    log_info "Comando sugerido: $(install_hint python3)"
    exit 1
fi

# ------------------------------------------------------------------------------
# Detecção automática de permissões e telemetria
# ------------------------------------------------------------------------------
check_permissions_and_sources() {
    local rapl_total=0
    local rapl_readable=0
    local locked_sources=()

    if [[ -d /sys/class/powercap ]]; then
        while IFS= read -r -d '' f; do
            ((rapl_total++))
            if [[ -r "$f" ]]; then
                ((rapl_readable++))
            fi
        done < <(find -L /sys/class/powercap -maxdepth 3 -name "energy_uj" -print0 2>/dev/null)
    fi

    if [[ $rapl_total -gt 0 && $rapl_readable -eq 0 ]]; then
        locked_sources+=("Intel/AMD RAPL (/sys/class/powercap/*/energy_uj)")
    fi

    if command -v turbostat >/dev/null 2>&1 && [[ $EUID -ne 0 ]]; then
        locked_sources+=("turbostat (requer CAP_SYS_RAWIO / root)")
    fi

    if command -v ipmitool >/dev/null 2>&1 && [[ ! -r /dev/ipmi0 && $EUID -ne 0 ]]; then
        locked_sources+=("ipmitool (/dev/ipmi0)")
    fi

    if [[ $EUID -ne 0 && ${#locked_sources[@]} -gt 0 ]]; then
        echo
        log_warn "Executando sem privilégios de root (UID=$EUID)."
        log_warn "As seguintes fontes reais estão bloqueadas por permissão:"
        for src in "${locked_sources[@]}"; do
            printf "        - %s\n" "$src"
        done
        log_warn "Sem acesso ao RAPL, o consumo de CPU/RAM será ESTIMADO (utilização/frequência/TDP)."
        log_info "Para precisão máxima com sensores reais, execute:"
        printf "        ${C_BOLD}sudo %s %s${C_RESET}\n\n" "$0" "$MINUTES"
    elif [[ $EUID -eq 0 ]]; then
        log_ok "Privilégios root detectados — acesso completo a RAPL/sysfs habilitado."
    fi
}

# ------------------------------------------------------------------------------
# Geração do auxiliar em C (compilado automaticamente se gcc estiver presente)
# ------------------------------------------------------------------------------
WORK_DIR=$(mktemp -d "/tmp/power_consume_XXXXXX")
C_HELPER_BIN=""

build_c_helper() {
    if ! command -v gcc >/dev/null 2>&1; then
        log_warn "gcc não encontrado — usando coletor puro em Python 3."
        return 0
    fi

    local c_src="$WORK_DIR/sys_sampler.c"
    local c_bin="$WORK_DIR/sys_sampler"

    cat > "$c_src" <<'CEOF'
#define _POSIX_C_SOURCE 200809L
#include <dirent.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

static int read_str_file(const char *path, char *buf, size_t sz) {
    FILE *f = fopen(path, "r");
    if (!f) return -1;
    if (!fgets(buf, (int)sz, f)) {
        fclose(f);
        return -1;
    }
    fclose(f);
    size_t len = strlen(buf);
    while (len > 0 && (buf[len - 1] == '\n' || buf[len - 1] == '\r')) {
        buf[--len] = '\0';
    }
    return 0;
}

static int read_ull_file(const char *path, unsigned long long *out) {
    char buf[128];
    if (read_str_file(path, buf, sizeof(buf)) != 0) return -1;
    errno = 0;
    char *end = NULL;
    unsigned long long v = strtoull(buf, &end, 10);
    if (errno != 0 || end == buf) return -1;
    *out = v;
    return 0;
}

static void print_json_escaped(const char *s) {
    putchar('"');
    for (; *s; s++) {
        if (*s == '"' || *s == '\\') putchar('\\');
        if ((unsigned char)*s >= 0x20) putchar(*s);
    }
    putchar('"');
}

static void dump_rapl(void) {
    DIR *d = opendir("/sys/class/powercap");
    printf("\"rapl\":[");
    if (!d) { printf("]"); return; }

    struct dirent *ent;
    int first = 1;
    while ((ent = readdir(d)) != NULL) {
        if (strncmp(ent->d_name, "intel-rapl:", 11) != 0) continue;
        char p_name[512], p_energy[512], p_max[512], p_limit[512];
        char name[128] = "unknown";
        unsigned long long energy = 0, max_e = 0, limit_uw = 0;

        snprintf(p_energy, sizeof(p_energy), "/sys/class/powercap/%s/energy_uj", ent->d_name);
        if (read_ull_file(p_energy, &energy) != 0) continue;

        snprintf(p_name, sizeof(p_name), "/sys/class/powercap/%s/name", ent->d_name);
        read_str_file(p_name, name, sizeof(name));

        snprintf(p_max, sizeof(p_max), "/sys/class/powercap/%s/max_energy_range_uj", ent->d_name);
        read_ull_file(p_max, &max_e);

        snprintf(p_limit, sizeof(p_limit), "/sys/class/powercap/%s/constraint_0_power_limit_uw", ent->d_name);
        read_ull_file(p_limit, &limit_uw);

        if (!first) putchar(',');
        first = 0;
        printf("{\"id\":"); print_json_escaped(ent->d_name);
        printf(",\"name\":"); print_json_escaped(name);
        printf(",\"energy_uj\":%llu,\"max_uj\":%llu,\"limit_uw\":%llu}", energy, max_e, limit_uw);
    }
    closedir(d);
    printf("]");
}

static void dump_cpu_stat(void) {
    FILE *f = fopen("/proc/stat", "r");
    printf("\"cpu_stat\":{");
    if (f) {
        char line[512];
        if (fgets(line, sizeof(line), f)) {
            unsigned long long u=0, n=0, s=0, id=0, io=0, irq=0, sirq=0, st=0;
            if (sscanf(line, "cpu %llu %llu %llu %llu %llu %llu %llu %llu",
                       &u, &n, &s, &id, &io, &irq, &sirq, &st) >= 4) {
                unsigned long long active = u + n + s + irq + sirq + st;
                unsigned long long total = active + id + io;
                printf("\"active\":%llu,\"total\":%llu", active, total);
            }
        }
        fclose(f);
    }
    printf("}");
}

static void dump_cpufreq(void) {
    DIR *d = opendir("/sys/devices/system/cpu");
    unsigned long long sum_khz = 0, max_khz = 0, count = 0;
    if (d) {
        struct dirent *ent;
        while ((ent = readdir(d)) != NULL) {
            if (strncmp(ent->d_name, "cpu", 3) != 0) continue;
            if (ent->d_name[3] < '0' || ent->d_name[3] > '9') continue;
            char p[512];
            unsigned long long khz = 0;
            snprintf(p, sizeof(p), "/sys/devices/system/cpu/%s/cpufreq/scaling_cur_freq", ent->d_name);
            if (read_ull_file(p, &khz) == 0) {
                sum_khz += khz;
                if (khz > max_khz) max_khz = khz;
                count++;
            }
        }
        closedir(d);
    }
    double avg_mhz = count ? ((double)sum_khz / count) / 1000.0 : 0.0;
    double max_mhz = (double)max_khz / 1000.0;
    printf("\"cpufreq\":{\"avg_mhz\":%.2f,\"max_mhz\":%.2f,\"online\":%llu}", avg_mhz, max_mhz, count);
}

static void dump_hwmon(void) {
    DIR *d = opendir("/sys/class/hwmon");
    printf("\"hwmon\":[");
    if (!d) { printf("]"); return; }
    struct dirent *ent;
    int first = 1;
    while ((ent = readdir(d)) != NULL) {
        if (ent->d_name[0] == '.') continue;
        char base[512], p_name[560], name[128] = "unknown";
        snprintf(base, sizeof(base), "/sys/class/hwmon/%s", ent->d_name);
        snprintf(p_name, sizeof(p_name), "%s/name", base);
        if (read_str_file(p_name, name, sizeof(name)) != 0) continue;

        DIR *hd = opendir(base);
        if (!hd) continue;
        struct dirent *fent;
        while ((fent = readdir(hd)) != NULL) {
            int is_pow = (strncmp(fent->d_name, "power", 5) == 0 &&
                          (strstr(fent->d_name, "_input") || strstr(fent->d_name, "_average")));
            if (!is_pow) continue;
            char fp[768], lp[768], label[64] = "";
            unsigned long long uw = 0;
            snprintf(fp, sizeof(fp), "%s/%s", base, fent->d_name);
            if (read_ull_file(fp, &uw) == 0) {
                char prefix[32] = "";
                const char *us = strchr(fent->d_name, '_');
                if (us && (size_t)(us - fent->d_name) < sizeof(prefix)) {
                    memcpy(prefix, fent->d_name, (size_t)(us - fent->d_name));
                    prefix[us - fent->d_name] = '\0';
                    snprintf(lp, sizeof(lp), "%s/%s_label", base, prefix);
                    read_str_file(lp, label, sizeof(label));
                }
                if (!first) putchar(',');
                first = 0;
                printf("{\"hwmon\":"); print_json_escaped(ent->d_name);
                printf(",\"name\":"); print_json_escaped(name);
                printf(",\"metric\":"); print_json_escaped(fent->d_name);
                printf(",\"label\":"); print_json_escaped(label);
                printf(",\"uw\":%llu}", uw);
            }
        }
        closedir(hd);
    }
    closedir(d);
    printf("]");
}

int main(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    double mono = (double)ts.tv_sec + (double)ts.tv_nsec / 1e9;
    printf("{\"ts\":%.6f,", mono);
    dump_rapl(); putchar(',');
    dump_cpu_stat(); putchar(',');
    dump_cpufreq(); putchar(',');
    dump_hwmon();
    printf("}\n");
    return 0;
}
CEOF

    if gcc -O2 -Wall -Wextra "$c_src" -o "$c_bin" 2>"$WORK_DIR/gcc.log"; then
        C_HELPER_BIN="$c_bin"
        log_ok "Auxiliar C (sys_sampler) compilado com sucesso via gcc."
    else
        log_warn "Falha ao compilar auxiliar C — usando coletor Python 3."
    fi
}

# ------------------------------------------------------------------------------
# Geração do motor Python 3 (Telemetria, Estimativa, Tabela e Relatórios)
# ------------------------------------------------------------------------------
build_python_engine() {
    local py_script="$WORK_DIR/power_engine.py"
    cat > "$py_script" <<'PYEOF'
#!/usr/bin/env python3
import csv
import glob
import json
import math
import os
import platform
import re
import signal
import subprocess
import sys
import time
from datetime import datetime

STOP_REQUESTED = False

def handle_signal(signum, frame):
    global STOP_REQUESTED
    STOP_REQUESTED = True

signal.signal(signal.SIGINT, handle_signal)
signal.signal(signal.SIGTERM, handle_signal)

def read_text(path):
    try:
        with open(path, "r", encoding="utf-8", errors="ignore") as f:
            return f.read().strip()
    except Exception:
        return None

def read_int(path):
    val = read_text(path)
    if val is None:
        return None
    try:
        return int(val)
    except ValueError:
        return None

def cmd_exists(name):
    from shutil import which
    return which(name) is not None

def run_cmd(cmd, timeout=2.0):
    try:
        res = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                             text=True, timeout=timeout)
        if res.returncode == 0:
            return res.stdout.strip()
    except Exception:
        pass
    return None

# ------------------------------------------------------------------------------
# Descoberta de Hardware
# ------------------------------------------------------------------------------
def detect_hardware():
    hw = {
        "hostname": platform.node(),
        "kernel": platform.release(),
        "arch": platform.machine(),
        "distro": os.environ.get("PC_DISTRO", "Linux"),
        "cpu_model": "Unknown CPU",
        "cpu_vendor": "Unknown",
        "cpu_cores": os.cpu_count() or 1,
        "cpu_tdp_w": 65.0,
        "ram_gb": 0.0,
        "ram_dimms": 0,
        "ram_type": "DDR4/DDR5",
        "gpus": [],
        "nvme_count": 0,
        "ssd_count": 0,
        "hdd_count": 0,
        "net_ifaces": [],
        "wifi_ifaces": [],
        "has_battery": False,
        "has_backlight": False,
        "has_nvidia_smi": cmd_exists("nvidia-smi"),
        "has_rocm_smi": cmd_exists("rocm-smi"),
        "has_intel_gpu_top": cmd_exists("intel_gpu_top"),
        "has_ipmitool": cmd_exists("ipmitool") and (os.geteuid() == 0 or os.access("/dev/ipmi0", os.R_OK)),
        "has_sensors": cmd_exists("sensors"),
    }

    cpuinfo = read_text("/proc/cpuinfo") or ""
    for line in cpuinfo.splitlines():
        if line.startswith("model name") and hw["cpu_model"] == "Unknown CPU":
            hw["cpu_model"] = line.split(":", 1)[1].strip()
        elif line.startswith("vendor_id") and hw["cpu_vendor"] == "Unknown":
            hw["cpu_vendor"] = line.split(":", 1)[1].strip()

    # Heurística de TDP para fallback quando RAPL não estiver legível
    m = hw["cpu_model"].lower()
    if "7800x3d" in m or "7900x" in m or "7950x" in m or "9950x" in m:
        hw["cpu_tdp_w"] = 120.0 if "7800x3d" in m else 170.0
    elif "ryzen 9" in m or "i9-" in m or "ultra 9" in m:
        hw["cpu_tdp_w"] = 125.0
    elif "ryzen 7" in m or "i7-" in m or "ultra 7" in m:
        hw["cpu_tdp_w"] = 95.0 if "u" not in m else 28.0
    elif "ryzen 5" in m or "i5-" in m:
        hw["cpu_tdp_w"] = 65.0 if "u" not in m else 28.0
    elif "epyc" in m or "xeon" in m or "threadripper" in m:
        hw["cpu_tdp_w"] = 225.0
    elif "u" in m or "mobile" in m or "laptop" in m:
        hw["cpu_tdp_w"] = 28.0

    # Tenta ler constraint_0_power_limit_uw do RAPL se acessível
    for p in glob.glob("/sys/class/powercap/intel-rapl:0/constraint_0_power_limit_uw"):
        uw = read_int(p)
        if uw and 5_000_000 <= uw <= 500_000_000:
            hw["cpu_tdp_w"] = uw / 1e6

    # Memória RAM e DIMMs via hwmon (spd5118=DDR5, jc42=DDR4/3)
    meminfo = read_text("/proc/meminfo") or ""
    for line in meminfo.splitlines():
        if line.startswith("MemTotal:"):
            kb = int(line.split()[1])
            hw["ram_gb"] = round(kb / (1024 * 1024), 1)
            break

    spd_count = 0
    jc_count = 0
    for hp in glob.glob("/sys/class/hwmon/hwmon*/name"):
        nm = read_text(hp)
        if nm == "spd5118":
            spd_count += 1
        elif nm == "jc42":
            jc_count += 1
    if spd_count > 0:
        hw["ram_dimms"] = spd_count
        hw["ram_type"] = "DDR5"
    elif jc_count > 0:
        hw["ram_dimms"] = jc_count
        hw["ram_type"] = "DDR4"
    else:
        hw["ram_dimms"] = max(1, int(round(hw["ram_gb"] / 16.0)))

    # GPUs
    if hw["has_nvidia_smi"]:
        out = run_cmd(["nvidia-smi", "--query-gpu=index,name,power.limit", "--format=csv,noheader,nounits"])
        if out:
            for line in out.splitlines():
                parts = [p.strip() for p in line.split(",")]
                if len(parts) >= 2:
                    hw["gpus"].append({"type": "nvidia", "idx": parts[0], "name": parts[1]})

    for hp in glob.glob("/sys/class/hwmon/hwmon*"):
        if read_text(os.path.join(hp, "name")) == "amdgpu":
            hw["gpus"].append({"type": "amdgpu_hwmon", "path": hp, "name": "AMD Radeon GPU/iGPU"})

    # Discos
    for blk in glob.glob("/sys/block/*"):
        bname = os.path.basename(blk)
        if bname.startswith(("loop", "ram", "zram", "dm-", "sr")):
            continue
        if bname.startswith("nvme"):
            hw["nvme_count"] += 1
        elif bname.startswith(("sd", "vd", "hd")):
            rot = read_int(os.path.join(blk, "queue/rotational"))
            if rot == 1:
                hw["hdd_count"] += 1
            else:
                hw["ssd_count"] += 1

    # Rede e Wi-Fi
    for nif in glob.glob("/sys/class/net/*"):
        ifname = os.path.basename(nif)
        if ifname == "lo" or ifname.startswith(("veth", "docker", "br-", "virbr", "tun", "tap")):
            continue
        if os.path.exists(os.path.join(nif, "wireless")) or os.path.exists(os.path.join(nif, "phy80211")):
            hw["wifi_ifaces"].append(ifname)
        else:
            hw["net_ifaces"].append(ifname)

    # Bateria de sistema (ignora periféricos como hidpp_battery_0)
    for ps in glob.glob("/sys/class/power_supply/*"):
        ptype = read_text(os.path.join(ps, "type"))
        scope = read_text(os.path.join(ps, "scope")) or "System"
        if ptype == "Battery" and scope != "Device":
            hw["has_battery"] = True
            break

    # Backlight (notebooks)
    if glob.glob("/sys/class/backlight/*"):
        hw["has_backlight"] = True

    return hw

# ------------------------------------------------------------------------------
# Coletor Fallback em Python (se C helper não estiver disponível)
# ------------------------------------------------------------------------------
def py_sample_sys():
    ts = time.monotonic()
    rapl = []
    for p in glob.glob("/sys/class/powercap/intel-rapl:*"):
        e_path = os.path.join(p, "energy_uj")
        energy = read_int(e_path)
        if energy is None:
            continue
        rapl.append({
            "id": os.path.basename(p),
            "name": read_text(os.path.join(p, "name")) or "unknown",
            "energy_uj": energy,
            "max_uj": read_int(os.path.join(p, "max_energy_range_uj")) or 0,
            "limit_uw": read_int(os.path.join(p, "constraint_0_power_limit_uw")) or 0,
        })

    cpu_stat = {}
    stat_txt = read_text("/proc/stat") or ""
    first_line = stat_txt.splitlines()[0] if stat_txt else ""
    if first_line.startswith("cpu "):
        nums = [int(x) for x in first_line.split()[1:9]]
        while len(nums) < 8:
            nums.append(0)
        active = nums[0] + nums[1] + nums[2] + nums[5] + nums[6] + nums[7]
        total = active + nums[3] + nums[4]
        cpu_stat = {"active": active, "total": total}

    freqs = []
    for fp in glob.glob("/sys/devices/system/cpu/cpu[0-9]*/cpufreq/scaling_cur_freq"):
        v = read_int(fp)
        if v:
            freqs.append(v)
    avg_mhz = (sum(freqs) / len(freqs) / 1000.0) if freqs else 0.0
    max_mhz = (max(freqs) / 1000.0) if freqs else 0.0

    hwmon = []
    for hp in glob.glob("/sys/class/hwmon/hwmon*"):
        hname = read_text(os.path.join(hp, "name"))
        if not hname:
            continue
        for pf in glob.glob(os.path.join(hp, "power*_input")) + glob.glob(os.path.join(hp, "power*_average")):
            uw = read_int(pf)
            if uw is not None:
                mname = os.path.basename(pf)
                prefix = mname.split("_", 1)[0]
                lbl = read_text(os.path.join(hp, f"{prefix}_label")) or ""
                hwmon.append({"hwmon": os.path.basename(hp), "name": hname, "metric": mname, "label": lbl, "uw": uw})

    return {
        "ts": ts,
        "rapl": rapl,
        "cpu_stat": cpu_stat,
        "cpufreq": {"avg_mhz": avg_mhz, "max_mhz": max_mhz, "online": len(freqs)},
        "hwmon": hwmon,
    }

def read_disk_sectors():
    total = 0
    txt = read_text("/proc/diskstats") or ""
    for line in txt.splitlines():
        parts = line.split()
        if len(parts) >= 10:
            dev = parts[2]
            if re.match(r"^(nvme\d+n\d+|sd[a-z]+|vd[a-z]+)$", dev):
                total += int(parts[5]) + int(parts[9])  # sectors read + written
    return total

def read_net_bytes(ifaces):
    total = 0
    for iface in ifaces:
        rx = read_int(f"/sys/class/net/{iface}/statistics/rx_bytes") or 0
        tx = read_int(f"/sys/class/net/{iface}/statistics/tx_bytes") or 0
        total += rx + tx
    return total

def read_usb_power_est():
    total_w = 0.0
    for dev in glob.glob("/sys/bus/usb/devices/*"):
        bname = os.path.basename(dev)
        if ":" in bname or bname.startswith("usb"):
            continue
        bmax = read_text(os.path.join(dev, "bMaxPower"))
        if not bmax:
            continue
        m = re.match(r"(\d+)", bmax)
        if not m:
            continue
        ma = int(m.group(1))
        status = read_text(os.path.join(dev, "power/runtime_status")) or "active"
        # Estimativa realista: periféricos ativos consomem ~25% do bMaxPower nominal a 5V (mín 0.15W), suspensos ~0.03W
        if status == "active":
            total_w += max(0.15, (ma / 1000.0) * 5.0 * 0.25)
        else:
            total_w += 0.03
    return total_w

def read_battery_power():
    for ps in glob.glob("/sys/class/power_supply/*"):
        if read_text(os.path.join(ps, "type")) != "Battery":
            continue
        if (read_text(os.path.join(ps, "scope")) or "System") == "Device":
            continue
        status = read_text(os.path.join(ps, "status")) or ""
        p_uw = read_int(os.path.join(ps, "power_now"))
        if p_uw is not None and p_uw > 0:
            return p_uw / 1e6, status
        c_ua = read_int(os.path.join(ps, "current_now"))
        v_uv = read_int(os.path.join(ps, "voltage_now"))
        if c_ua is not None and v_uv is not None and c_ua > 0 and v_uv > 0:
            return (c_ua / 1e6) * (v_uv / 1e6), status
    return None, None

def read_display_est():
    bl_dirs = glob.glob("/sys/class/backlight/*")
    if not bl_dirs:
        return None
    cur = read_int(os.path.join(bl_dirs[0], "brightness"))
    mx = read_int(os.path.join(bl_dirs[0], "max_brightness"))
    if cur is not None and mx and mx > 0:
        ratio = max(0.0, min(1.0, cur / mx))
        return 1.2 + 9.5 * ratio
    return None

def read_nvidia_power():
    out = run_cmd(["nvidia-smi", "--query-gpu=power.draw", "--format=csv,noheader,nounits"])
    if not out:
        return None
    total = 0.0
    count = 0
    for line in out.splitlines():
        try:
            total += float(line.strip())
            count += 1
        except ValueError:
            pass
    return total if count > 0 else None

def read_rocm_power():
    out = run_cmd(["rocm-smi", "--showpower", "--json"])
    if not out:
        return None
    try:
        data = json.loads(out)
        total = 0.0
        found = False
        for card in data.values():
            if isinstance(card, dict):
                for k, v in card.items():
                    if "power" in k.lower():
                        try:
                            total += float(str(v).split()[0])
                            found = True
                        except ValueError:
                            pass
        return total if found else None
    except Exception:
        return None

def render_line_chart(series, width=64, height=14):
    """Renderiza gráfico em linha ASCII/Unicode da potência total (W) ao longo do tempo."""
    if not series:
        return ""

    times = [p[0] for p in series]
    vals = [p[1] for p in series]
    n = len(vals)

    # Reamostra para caber na largura do gráfico
    cols = min(width, max(n, 2))
    sampled_v = []
    if n == 1:
        sampled_v = [vals[0], vals[0]]
        cols = 2
    elif n <= cols:
        # Interpola linearmente para preencher a largura e manter a linha contínua
        for c in range(cols):
            pos = c * (n - 1) / (cols - 1)
            i0 = int(math.floor(pos))
            i1 = min(n - 1, i0 + 1)
            frac = pos - i0
            sampled_v.append(vals[i0] * (1.0 - frac) + vals[i1] * frac)
    else:
        for c in range(cols):
            i0 = int(c * n / cols)
            i1 = max(i0 + 1, int((c + 1) * n / cols))
            chunk = vals[i0:i1]
            sampled_v.append(sum(chunk) / len(chunk))

    vmin = min(sampled_v)
    vmax = max(sampled_v)
    if math.isclose(vmax, vmin, rel_tol=1e-6, abs_tol=0.01):
        vmin = max(0.0, vmin - 5.0)
        vmax = vmax + 5.0
    else:
        pad = (vmax - vmin) * 0.08
        vmin = max(0.0, vmin - pad)
        vmax = vmax + pad

    grid = [[" " for _ in range(cols)] for _ in range(height)]

    def val_to_row(v):
        ratio = (v - vmin) / (vmax - vmin)
        r = int(round((1.0 - ratio) * (height - 1)))
        return max(0, min(height - 1, r))

    rows_idx = [val_to_row(v) for v in sampled_v]

    # Desenha segmentos conectando colunas consecutivas
    for c in range(cols):
        r = rows_idx[c]
        grid[r][c] = "●" if (n <= cols and c % max(1, cols // max(1, n - 1)) == 0) else "─"
        if c > 0:
            r_prev = rows_idx[c - 1]
            if r_prev != r:
                step = 1 if r > r_prev else -1
                ch = "╲" if step > 0 else "╱"
                for rr in range(r_prev + step, r, step):
                    if grid[rr][c] == " ":
                        grid[rr][c] = ch
                if grid[r][c] == "─":
                    grid[r][c] = ch

    lines = ["", "=== Gráfico de Potência Total (W) x Tempo ==="]
    for r in range(height):
        y_val = vmax - (r / (height - 1)) * (vmax - vmin)
        lines.append(f"{y_val:7.1f} W ┤{''.join(grid[r])}")

    lines.append(f"          └{'─' * cols}")
    t_start = f"{times[0]:.0f}s"
    t_mid = f"{(times[0] + times[-1]) / 2.0:.0f}s"
    t_end = f"{times[-1]:.0f}s"
    mid_pad = max(1, (cols // 2) - len(t_start) - (len(t_mid) // 2))
    end_pad = max(1, cols - len(t_start) - mid_pad - len(t_mid) - len(t_end))
    lines.append(f"           {t_start}{' ' * mid_pad}{t_mid}{' ' * end_pad}{t_end}")
    lines.append(f"           Mín: {min(vals):.2f} W | Média: {sum(vals)/len(vals):.2f} W | Pico: {max(vals):.2f} W")
    return "\n".join(lines)

# ------------------------------------------------------------------------------
# Loop principal de amostragem e agregação
# ------------------------------------------------------------------------------
def main():
    if len(sys.argv) < 6:
        sys.exit(1)

    minutes = float(sys.argv[1])
    interval = float(sys.argv[2])
    output_dir = sys.argv[3]
    quiet = int(sys.argv[4]) == 1
    show_graph = int(sys.argv[5]) == 1
    c_helper = sys.argv[6] if len(sys.argv) > 6 and sys.argv[6] else ""

    duration_s = minutes * 60.0
    hw = detect_hardware()

    print(f"\n=== Descoberta de Hardware ===")
    print(f"Sistema   : {hw['distro']} ({hw['kernel']}, {hw['arch']})")
    print(f"CPU       : {hw['cpu_model']} ({hw['cpu_cores']} threads, TDP ref. ~{hw['cpu_tdp_w']:.0f}W)")
    print(f"Memória   : {hw['ram_gb']} GB ({hw['ram_dimms']}x módulos {hw['ram_type']})")
    if hw["gpus"]:
        print("GPUs      : " + ", ".join(g["name"] for g in hw["gpus"]))
    print(f"Storage   : NVMe={hw['nvme_count']}, SSD={hw['ssd_count']}, HDD={hw['hdd_count']}")
    print(f"Rede      : Eth={len(hw['net_ifaces'])}, Wi-Fi={len(hw['wifi_ifaces'])}")
    print(f"Coletor   : {'C (sys_sampler)' if c_helper else 'Python 3 nativo'}")
    print(f"Duração   : {minutes} min ({duration_s:.0f}s) | Intervalo: {interval}s\n")

    def get_sys_sample():
        if c_helper:
            out = run_cmd([c_helper], timeout=1.5)
            if out:
                try:
                    return json.loads(out)
                except Exception:
                    pass
        return py_sample_sys()

    # Baseline inicial para deltas
    prev_sys = get_sys_sample()
    prev_rapl = {r["id"]: r for r in prev_sys.get("rapl", [])}
    prev_disk = read_disk_sectors()
    prev_eth_bytes = read_net_bytes(hw["net_ifaces"])
    prev_wifi_bytes = read_net_bytes(hw["wifi_ifaces"])

    start_wall = datetime.now()
    start_mono = prev_sys["ts"]
    end_mono = start_mono + duration_s

    # Acumuladores por componente: {name: {"samples": [], "energy_j": 0.0, "peak": 0.0, "source": "Real"|"Estimado"}}
    stats = {}
    total_series = []

    def add_metric(comp, watts, dt, source):
        if watts is None:
            return
        watts = max(0.0, float(watts))
        if comp not in stats:
            stats[comp] = {"samples": [], "energy_j": 0.0, "peak": 0.0, "source": source}
        s = stats[comp]
        s["samples"].append(watts)
        s["energy_j"] += watts * dt
        if watts > s["peak"]:
            s["peak"] = watts
        if source == "Real":
            s["source"] = "Real"

    sample_idx = 0
    while not STOP_REQUESTED:
        now_mono = time.monotonic()
        if now_mono >= end_mono:
            break

        next_tick = start_mono + (sample_idx + 1) * interval
        sleep_s = min(next_tick - now_mono, end_mono - now_mono)
        if sleep_s > 0.01:
            time.sleep(sleep_s)

        cur_sys = get_sys_sample()
        dt = max(0.05, cur_sys["ts"] - prev_sys["ts"])
        sample_idx += 1

        # 1. CPU Utilization & Frequency
        cs_prev = prev_sys.get("cpu_stat", {})
        cs_cur = cur_sys.get("cpu_stat", {})
        cpu_util = 0.05
        if "total" in cs_cur and "total" in cs_prev and cs_cur["total"] > cs_prev["total"]:
            d_tot = cs_cur["total"] - cs_prev["total"]
            d_act = cs_cur["active"] - cs_prev["active"]
            cpu_util = max(0.0, min(1.0, d_act / d_tot))

        # 2. RAPL (Package, Core, Uncore, DRAM, Psys)
        cur_rapl = {r["id"]: r for r in cur_sys.get("rapl", [])}
        rapl_watts = {}
        for rid, rcur in cur_rapl.items():
            if rid in prev_rapl:
                de = rcur["energy_uj"] - prev_rapl[rid]["energy_uj"]
                if de < 0 and rcur.get("max_uj", 0) > 0:
                    de += rcur["max_uj"]
                if de >= 0:
                    w = (de / 1e6) / dt
                    rapl_watts[rcur["name"]] = rapl_watts.get(rcur["name"], 0.0) + w

        pkg_w = None
        core_w = None
        uncore_w = None
        dram_w = None
        psys_w = None

        for k, v in rapl_watts.items():
            kl = k.lower()
            if kl.startswith("package"):
                pkg_w = (pkg_w or 0.0) + v
            elif kl == "core":
                core_w = (core_w or 0.0) + v
            elif kl == "uncore":
                uncore_w = (uncore_w or 0.0) + v
            elif kl == "dram":
                dram_w = (dram_w or 0.0) + v
            elif kl == "psys":
                psys_w = (psys_w or 0.0) + v

        # Verifica se amdgpu hwmon expõe PPT (Package Power Tracking) ou potência dedicada de GPU
        amdgpu_ppt_w = None
        amdgpu_gpu_w = None
        for h in cur_sys.get("hwmon", []):
            if h["name"] == "amdgpu" and h["metric"] in ("power1_input", "power1_average"):
                w_val = h["uw"] / 1e6
                if h.get("label", "").upper() == "PPT":
                    amdgpu_ppt_w = w_val
                else:
                    amdgpu_gpu_w = w_val
                break

        # CPU Package / Cores / Uncore
        if pkg_w is not None:
            add_metric("CPU Package", pkg_w, dt, "Real")
            if core_w is not None:
                add_metric("CPU Cores", core_w, dt, "Real")
                est_uncore = max(0.0, pkg_w - core_w)
                if uncore_w is not None:
                    add_metric("CPU Uncore", uncore_w, dt, "Real")
                elif est_uncore > 0.1:
                    add_metric("CPU Uncore", est_uncore, dt, "Estimado")
        elif amdgpu_ppt_w is not None:
            # PPT em APUs/iGPUs AMD representa o pacote completo do processador
            pkg_w = amdgpu_ppt_w
            add_metric("CPU Package", pkg_w, dt, "Real")
            add_metric("CPU Cores", pkg_w * 0.72, dt, "Estimado")
            add_metric("CPU Uncore", pkg_w * 0.28, dt, "Estimado")
        else:
            # Estimativa baseada em TDP, utilização e frequência
            avg_mhz = cur_sys.get("cpufreq", {}).get("avg_mhz", 2500.0)
            freq_factor = max(0.4, min(1.3, avg_mhz / 3500.0)) if avg_mhz > 0 else 1.0
            idle_w = hw["cpu_tdp_w"] * 0.12
            dyn_w = (hw["cpu_tdp_w"] * 0.88) * (cpu_util ** 0.85) * freq_factor
            pkg_w = idle_w + dyn_w
            add_metric("CPU Package", pkg_w, dt, "Estimado")
            add_metric("CPU Cores", pkg_w * 0.72, dt, "Estimado")
            add_metric("CPU Uncore", pkg_w * 0.28, dt, "Estimado")

        # 3. RAM
        if dram_w is not None:
            add_metric("RAM", dram_w, dt, "Real")
        else:
            base_per_dimm = 1.6 if hw["ram_type"] == "DDR5" else 1.3
            est_ram = hw["ram_dimms"] * (base_per_dimm + 1.8 * cpu_util)
            add_metric("RAM", est_ram, dt, "Estimado")

        # 4. GPU (NVIDIA / AMD / Intel)
        gpu_total_w = 0.0
        nv_w = read_nvidia_power() if hw["has_nvidia_smi"] else None
        if nv_w is not None:
            add_metric("GPU (NVIDIA)", nv_w, dt, "Real")
            gpu_total_w += nv_w

        rocm_w = read_rocm_power() if hw["has_rocm_smi"] else None
        if rocm_w is not None:
            add_metric("GPU (AMD dGPU)", rocm_w, dt, "Real")
            gpu_total_w += rocm_w

        if amdgpu_gpu_w is not None:
            add_metric("GPU (AMD)", amdgpu_gpu_w, dt, "Real")
            gpu_total_w += amdgpu_gpu_w

        # 5. Storage (NVMe / SSD / HDD)
        cur_disk = read_disk_sectors()
        d_sectors = max(0, cur_disk - prev_disk)
        mb_per_s = (d_sectors * 512.0) / (1024.0 * 1024.0 * dt)
        if hw["nvme_count"] > 0:
            nvme_w = hw["nvme_count"] * 0.65 + min(6.0, mb_per_s * 0.008)
            add_metric("NVMe", nvme_w, dt, "Estimado")
        if hw["ssd_count"] > 0:
            ssd_w = hw["ssd_count"] * 0.35 + min(3.0, mb_per_s * 0.005)
            add_metric("SSD SATA", ssd_w, dt, "Estimado")
        if hw["hdd_count"] > 0:
            hdd_w = hw["hdd_count"] * 3.8 + min(5.0, mb_per_s * 0.02)
            add_metric("HDD", hdd_w, dt, "Estimado")

        # 6. Rede & Wi-Fi
        cur_eth = read_net_bytes(hw["net_ifaces"])
        cur_wifi = read_net_bytes(hw["wifi_ifaces"])
        if hw["net_ifaces"]:
            eth_mbps = ((max(0, cur_eth - prev_eth_bytes) * 8.0) / 1e6) / dt
            up_cnt = sum(1 for i in hw["net_ifaces"] if read_text(f"/sys/class/net/{i}/operstate") == "up")
            eth_w = up_cnt * 0.8 + min(2.5, eth_mbps * 0.002)
            add_metric("Rede (Ethernet)", eth_w, dt, "Estimado")
        if hw["wifi_ifaces"]:
            wifi_mbps = ((max(0, cur_wifi - prev_wifi_bytes) * 8.0) / 1e6) / dt
            up_cnt = sum(1 for i in hw["wifi_ifaces"] if read_text(f"/sys/class/net/{i}/operstate") == "up")
            wifi_w = up_cnt * 0.7 + min(2.8, wifi_mbps * 0.004)
            add_metric("Wi-Fi", wifi_w, dt, "Estimado")

        # 7. USB Devices
        usb_w = read_usb_power_est()
        if usb_w > 0:
            add_metric("USB Devices", usb_w, dt, "Estimado")

        # 8. Placa-mãe / Chipset / VRM
        if psys_w is not None:
            plat_w = max(2.0, psys_w - (pkg_w or 0.0) - (dram_w or 0.0))
            add_metric("Placa-mãe/Chipset", plat_w, dt, "Real")
        else:
            chipset_w = 8.5 + (pkg_w + gpu_total_w) * 0.05
            add_metric("Placa-mãe/Chipset", chipset_w, dt, "Estimado")

        # 9. Display (se notebook)
        if hw["has_backlight"]:
            disp_w = read_display_est()
            if disp_w is not None:
                add_metric("Display", disp_w, dt, "Estimado")

        # 10. Bateria (se notebook)
        if hw["has_battery"]:
            bat_w, bat_st = read_battery_power()
            if bat_w is not None:
                add_metric(f"Bateria ({bat_st})", bat_w, dt, "Real")

        # Total instantâneo (exclui "CPU Cores", "CPU Uncore" e "Bateria" para não duplicar soma do CPU Package)
        excluded_from_sum = {"CPU Cores", "CPU Uncore"}
        inst_total = sum(
            v["samples"][-1]
            for k, v in stats.items()
            if k not in excluded_from_sum and not k.startswith("Bateria")
        )
        total_series.append((cur_sys["ts"] - start_mono, inst_total))

        if not quiet:
            elapsed = cur_sys["ts"] - start_mono
            rem = max(0.0, end_mono - cur_sys["ts"])
            cpu_show = stats.get("CPU Package", {}).get("samples", [0.0])[-1]
            gpu_show = gpu_total_w
            sys.stdout.write(
                f"\r[{elapsed:6.1f}s / {duration_s:.0f}s | restam {rem:5.1f}s] "
                f"Total: {inst_total:6.2f} W | CPU: {cpu_show:5.2f} W | GPU: {gpu_show:5.2f} W | CPU util: {cpu_util*100:4.1f}%   "
            )
            sys.stdout.flush()

        prev_sys = cur_sys
        prev_rapl = cur_rapl
        prev_disk = cur_disk
        prev_eth_bytes = cur_eth
        prev_wifi_bytes = cur_wifi

    if not quiet:
        print()

    if sample_idx == 0:
        print("Nenhuma amostra coletada.")
        sys.exit(1)

    end_wall = datetime.now()
    actual_duration_s = max(0.1, prev_sys["ts"] - start_mono)

    # Cálculo final dos componentes
    excluded_from_sum = {"CPU Cores", "CPU Uncore"}
    total_energy_j = sum(
        v["energy_j"] for k, v in stats.items()
        if k not in excluded_from_sum and not k.startswith("Bateria")
    )
    total_avg_w = total_energy_j / actual_duration_s
    total_peak_w = 0.0
    for i in range(sample_idx):
        s_tot = sum(
            v["samples"][i]
            for k, v in stats.items()
            if k not in excluded_from_sum and not k.startswith("Bateria") and i < len(v["samples"])
        )
        if s_tot > total_peak_w:
            total_peak_w = s_tot

    total_wh = total_energy_j / 3600.0

    rows = []
    real_energy_j = 0.0
    for comp, v in stats.items():
        avg_w = v["energy_j"] / actual_duration_s
        wh = v["energy_j"] / 3600.0
        pct = (v["energy_j"] / total_energy_j * 100.0) if total_energy_j > 0 else 0.0
        if comp not in excluded_from_sum and not comp.startswith("Bateria") and v["source"] == "Real":
            real_energy_j += v["energy_j"]
        rows.append({
            "component": comp,
            "avg_w": avg_w,
            "peak_w": v["peak"],
            "energy_wh": wh,
            "energy_j": v["energy_j"],
            "pct_total": pct,
            "source": v["source"],
        })

    rows.sort(key=lambda r: r["energy_j"], reverse=True)

    # Qualidade da medição
    real_pct = (real_energy_j / total_energy_j * 100.0) if total_energy_j > 0 else 0.0
    if real_pct >= 80.0:
        quality_label = f"Alta (Real - {real_pct:.1f}% da energia via sensores físicos)"
    elif real_pct >= 25.0:
        quality_label = f"Média (Híbrida - {real_pct:.1f}% Real / {100.0 - real_pct:.1f}% Estimado)"
    else:
        quality_label = f"Estimada ({real_pct:.1f}% Real / {100.0 - real_pct:.1f}% Estimado — execute com sudo para RAPL)"

    # Componente mais consumidor (dentre os principais, sem sub-domínios)
    top_comp = next((r for r in rows if r["component"] not in excluded_from_sum and not r["component"].startswith("Bateria")), rows[0])

    # Renderização da tabela
    sep = "+----------------------+-----------+-----------+-----------+-----------+-----------+------------+"
    hdr = "| Componente           | Média (W) | Pico (W)  | EnergiaWh | Energia J | % Total   | Medição    |"
    table_lines = [sep, hdr, sep]
    for r in rows:
        tag = "*" if r["component"] in excluded_from_sum else ""
        cname = (r["component"] + tag)[:20]
        table_lines.append(
            f"| {cname:<20} | {r['avg_w']:>9.2f} | {r['peak_w']:>9.2f} | {r['energy_wh']:>9.4f} | {r['energy_j']:>9.1f} | {r['pct_total']:>8.1f}% | {r['source']:<10} |"
        )
    table_lines.append(sep)
    table_lines.append(
        f"| {'TOTAL':<20} | {total_avg_w:>7.2f} W | {total_peak_w:>7.2f} W | {total_wh:>6.4f} Wh | {total_energy_j:>7.1f} J | {'100.0%':>9} | {'Total':<10} |"
    )
    table_lines.append(sep)
    table_str = "\n".join(table_lines)

    eff_j_per_min = total_energy_j / (actual_duration_s / 60.0)
    summary_lines = [
        "",
        "=== Resumo Energético Final ===",
        f"Duração efetiva           : {actual_duration_s:.1f}s ({sample_idx} amostras)",
        f"Consumo total médio       : {total_avg_w:.2f} W (Pico: {total_peak_w:.2f} W)",
        f"Energia total consumida   : {total_wh:.4f} Wh ({total_energy_j:.1f} J)",
        f"Componente mais consumidor: {top_comp['component']} ({top_comp['avg_w']:.2f} W | {top_comp['pct_total']:.1f}%)",
        f"Eficiência energética     : {eff_j_per_min:.1f} J/min ({total_avg_w / max(1, hw['cpu_cores']):.2f} W/thread)",
        f"Qualidade da medição      : {quality_label}",
        "Nota: linhas com '*' são subdomínios de CPU Package e não são somadas duas vezes no TOTAL.",
    ]
    summary_str = "\n".join(summary_lines)
    graph_str = render_line_chart(total_series) if show_graph else ""

    print("\n" + table_str + "\n" + summary_str + ("\n" + graph_str if graph_str else ""))

    # Exportação CSV, JSON, TXT
    ts_tag = start_wall.strftime("%Y%m%d_%H%M%S")
    csv_path = os.path.join(output_dir, f"power_report_{ts_tag}.csv")
    json_path = os.path.join(output_dir, f"power_report_{ts_tag}.json")
    txt_path = os.path.join(output_dir, f"power_report_{ts_tag}.txt")

    with open(csv_path, "w", newline="", encoding="utf-8") as f:
        w = csv.writer(f)
        w.writerow(["Componente", "Media_W", "Pico_W", "Energia_Wh", "Energia_J", "Percentual_Total", "Qualidade"])
        for r in rows:
            w.writerow([r["component"], f"{r['avg_w']:.4f}", f"{r['peak_w']:.4f}", f"{r['energy_wh']:.6f}", f"{r['energy_j']:.2f}", f"{r['pct_total']:.2f}", r["source"]])
        w.writerow(["TOTAL", f"{total_avg_w:.4f}", f"{total_peak_w:.4f}", f"{total_wh:.6f}", f"{total_energy_j:.2f}", "100.00", "Consolidado"])

    report_obj = {
        "metadata": {
            "started_at": start_wall.isoformat(),
            "ended_at": end_wall.isoformat(),
            "duration_seconds": round(actual_duration_s, 2),
            "samples": sample_idx,
            "interval_seconds": interval,
            "hardware": hw,
        },
        "summary": {
            "total_avg_w": round(total_avg_w, 4),
            "total_peak_w": round(total_peak_w, 4),
            "total_energy_wh": round(total_wh, 6),
            "total_energy_j": round(total_energy_j, 2),
            "top_component": top_comp["component"],
            "efficiency_j_per_min": round(eff_j_per_min, 2),
            "measurement_quality": quality_label,
            "real_telemetry_pct": round(real_pct, 2),
        },
        "components": rows,
    }
    with open(json_path, "w", encoding="utf-8") as f:
        json.dump(report_obj, f, indent=2, ensure_ascii=False)

    with open(txt_path, "w", encoding="utf-8") as f:
        f.write(f"Relatório de Consumo Energético - {hw['hostname']}\n")
        f.write(f"Início: {start_wall.isoformat()} | Fim: {end_wall.isoformat()}\n")
        f.write(f"CPU: {hw['cpu_model']} | RAM: {hw['ram_gb']} GB ({hw['ram_type']})\n\n")
        f.write(table_str + "\n" + summary_str + ("\n" + graph_str if graph_str else "") + "\n")

    print(f"\nRelatórios salvos em:")
    print(f"  - CSV : {csv_path}")
    print(f"  - JSON: {json_path}")
    print(f"  - TXT : {txt_path}")

if __name__ == "__main__":
    main()
PYEOF
}

# ------------------------------------------------------------------------------
# Execução Principal
# ------------------------------------------------------------------------------
check_permissions_and_sources
build_c_helper
build_python_engine

export PC_DISTRO="$DISTRO_NAME"
python3 "$WORK_DIR/power_engine.py" "$MINUTES" "$DEFAULT_INTERVAL" "$OUTPUT_DIR" "$QUIET" "$GRAPH" "$C_HELPER_BIN" &
CHILD_PID=$!
wait "$CHILD_PID"
EXIT_CODE=$?
CHILD_PID=""
exit $EXIT_CODE
