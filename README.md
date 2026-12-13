# power_consume.sh

[![Tests](https://github.com/druzo/PowerConsume/actions/workflows/tests.yml/badge.svg)](https://github.com/druzo/PowerConsume/actions/workflows/tests.yml)

Script shell modular para Linux que monitora, mede e estima o consumo energético detalhado de hardware por componente ao longo de um período definido em minutos.

## Recursos

- **Telemetria real automática**:
  - Intel/AMD RAPL (`/sys/class/powercap`)
  - `hwmon` (incluindo `amdgpu` PPT/GPU, `nvme`, `spd5118`, `jc42`, `k10temp`, etc.)
  - `nvidia-smi` (GPUs NVIDIA) e `rocm-smi` (GPUs AMD)
  - ACPI / `/sys/class/power_supply` (baterias de notebook, ignorando periféricos como `hidpp_battery_*`)
  - `turbostat`, `ipmitool` e `sensors` quando disponíveis e permitidos
- **Estimativa inteligente (fallback)**:
  - Quando sensores físicos não estão disponíveis para algum componente (ou sem `sudo`), estima o consumo usando utilização, frequência, TDP, contagem de DIMMs DDR4/DDR5, I/O de disco (`/proc/diskstats`), tráfego de rede/Wi-Fi (`/sys/class/net`), dispositivos USB (`bMaxPower` + estado `runtime_status`) e brilho de tela (`/sys/class/backlight`).
- **Baixo overhead**:
  - Compila automaticamente um auxiliar nativo em C (`gcc`) para leitura rápida de `sysfs`/`procfs`, com fallback transparente para Python 3.
- **Relatórios e Visualização**:
  - Tabela consolidada no terminal (`Média W`, `Pico W`, `Energia Wh`, `Energia J`, `% Total`, `Medição`)
  - Gráfico em linha opcional (`Potência Total (W) x Tempo`) via `-g` / `--graph`
  - Exportação automática em **CSV**, **JSON** e **TXT**

## Requisitos

- **Obrigatório**: `bash`, `python3`
- **Recomendado**: `gcc` (para compilação automática do coletor C de baixo overhead)
- **Opcionais (detecção automática)**: `nvidia-smi`, `rocm-smi`, `lm-sensors`, `turbostat`, `ipmitool`

Compatível com Ubuntu, Debian, Fedora, Arch, Rocky e AlmaLinux.

## Uso

```bash
chmod +x power_consume.sh
./power_consume.sh <minutos> [opções]
```

### Opções

| Opção | Descrição |
|---|---|
| `-i, --interval <seg>` | Intervalo de amostragem em segundos (padrão: `1`) |
| `-o, --output-dir <dir>` | Diretório de saída para os relatórios CSV, JSON e TXT (padrão: `.`) |
| `-g, --graph` | Exibe gráfico em linha (`Potência W x Tempo`) ao final e no `.txt` |
| `-rtg, --real-time-graph` | Exibe gráfico em linha atualizado em tempo real durante a coleta |
| `-ro, --rich-output` | Substitui a saída console por dashboard gráfico (`Matplotlib`/`Tkinter` ou `Rich` TUI em headless); integra o gráfico ao vivo quando usado com `-rtg` |
| `-q, --quiet` | Suprime o progresso ao vivo segundo a segundo |
| `-h, --help` | Exibe a mensagem de ajuda |

### Exemplos

Monitorar por 5 minutos com acesso completo ao RAPL (`sudo` recomendado):

```bash
sudo ./power_consume.sh 5
```

Monitorar por 1 minuto exibindo gráfico de potência ao final e salvando em `./relatorios`:

```bash
./power_consume.sh 1 -g -o ./relatorios
```

Monitorar com intervalo de 0.5 segundos em modo silencioso:

```bash
sudo ./power_consume.sh 2 -i 0.5 -q -g
```

Monitorar com gráfico em tempo real no terminal (`-rtg`) ou dashboard gráfico integrado (`-ro -rtg`):

```bash
./power_consume.sh 2 -rtg
./power_consume.sh 2 -ro -rtg
```

## Permissões

Em kernels Linux modernos, os contadores RAPL (`/sys/class/powercap/*/energy_uj`) têm permissão restrita a `root` (`0400`).
Ao executar sem `sudo`, o script detecta automaticamente as fontes bloqueadas, exibe um aviso e utiliza fallback por estimativa (ou sensores acessíveis como `nvidia-smi` e `amdgpu` `hwmon`). Para máxima precisão, execute com `sudo`.

## Saídas Geradas

Ao final de cada execução (ou ao interromper com `Ctrl+C`), são gerados no diretório de saída:

- `power_report_YYYYMMDD_HHMMSS.csv`
- `power_report_YYYYMMDD_HHMMSS.json`
- `power_report_YYYYMMDD_HHMMSS.txt`
