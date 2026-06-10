#!/usr/bin/env bash
#
# config_generator.sh — 嵌入式设备配置文件批量生成器
#
# 功能: 解析 JSON 配置文件模板，根据板型定义批量生成不同板型的配置文件。
# 依赖: jq (>= 1.6)
# 用法:
#   ./config_generator.sh [-t TEMPLATE] [-b BOARDS] [-o OUTPUT_DIR] [-n BOARD_NAME] [-i] [-h]
#
#   -t TEMPLATE    模板文件路径       (默认: 脚本同目录下的 template.json)
#   -b BOARDS      板型定义文件路径   (默认: 脚本同目录下的 boards.json)
#   -o OUTPUT_DIR  输出目录           (默认: ./output)
#   -n BOARD_NAME  只生成指定板型     (可多次指定，不指定则生成全部)
#   -i             交互模式：手动输入变量值
#   -h             显示帮助信息

set -euo pipefail

# ── 辅助函数 ────────────────────────────────────────────────

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

# 颜色输出（仅在终端时启用）
if [[ -t 1 ]]; then
  RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
  CYAN='\033[0;36m'; BOLD='\033[1m'; NC='\033[0m'
else
  RED=''; GREEN=''; YELLOW=''; CYAN=''; BOLD=''; NC=''
fi

log_info()  { echo -e "${GREEN}[INFO]${NC}  $*"; }
log_warn()  { echo -e "${YELLOW}[WARN]${NC}  $*"; }
log_error() { echo -e "${RED}[ERROR]${NC} $*" >&2; }

die() { log_error "$@"; exit 1; }

usage() {
  sed -n '/^# 用法:/,/^$/p' "$0" | sed 's/^# \{0,1\}//'
  exit 0
}

# ── 依赖检查 ────────────────────────────────────────────────

check_deps() {
  command -v jq &>/dev/null || die "需要安装 jq。请运行: apt-get install jq / brew install jq"

  # 检查 jq 版本（需要 1.6+ 以支持 --argjson 等特性）
  local jq_version
  jq_version="$(jq --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+' | head -1)"
  local major minor
  major="${jq_version%%.*}"
  minor="${jq_version##*.}"
  if (( major < 1 || (major == 1 && minor < 6) )); then
    die "jq 版本过低 (${jq_version})，需要 >= 1.6"
  fi
}

# ── 模板变量替换 ─────────────────────────────────────────────

# 读取模板内容，将所有 {{VAR}} 替换为 variables 中对应的值
# 参数: $1 = template_file, $2 = variables_json (jq object)
render_template() {
  local template_file="$1"
  local vars_json="$2"
  local content

  content="$(cat "$template_file")"

  # 获取所有变量名
  local var_names
  var_names="$(echo "$vars_json" | jq -r 'keys[]')"

  # 逐个替换 {{VAR}}
  while IFS= read -r var_name; do
    local var_value
    var_value="$(echo "$vars_json" | jq -r --arg k "$var_name" '.[$k]')"
    # 使用 bash 字符串替换（处理特殊字符）
    content="${content//\{\{${var_name}\}\}/${var_value}}"
  done <<< "$var_names"

  # 检查是否还有未替换的变量
  local unresolved
  unresolved="$(echo "$content" | grep -oE '\{\{[A-Z_0-9]+\}\}' | sort -u || true)"
  if [[ -n "$unresolved" ]]; then
    log_warn "以下变量未在板型定义中找到，保留原样:"
    echo "$unresolved" | sed 's/^/    /'
  fi

  # 尝试用 jq 格式化输出（如果结果是合法 JSON）
  if echo "$content" | jq . &>/dev/null 2>&1; then
    echo "$content" | jq .
  else
    echo "$content"
  fi
}

# ── 从板型定义生成 ──────────────────────────────────────────

generate_from_boards() {
  local template_file="$1"
  local boards_file="$2"
  local output_dir="$3"
  shift 3
  local selected_boards=("$@")

  [[ -f "$template_file" ]] || die "模板文件不存在: $template_file"
  [[ -f "$boards_file" ]]   || die "板型定义文件不存在: $boards_file"

  # 验证 JSON 合法性
  jq empty "$template_file" 2>/dev/null || die "模板文件格式错误（非法 JSON）: $template_file"
  jq empty "$boards_file"   2>/dev/null || die "板型定义文件格式错误（非法 JSON）: $boards_file"

  # 获取所有板型名称
  local all_board_names
  all_board_names="$(jq -r '.boards | keys[]' "$boards_file")"

  # 如果用户指定了板型，验证其存在
  local boards_to_generate=()
  if (( ${#selected_boards[@]} > 0 )); then
    for board in "${selected_boards[@]}"; do
      if echo "$all_board_names" | grep -qx "$board"; then
        boards_to_generate+=("$board")
      else
        die "未知的板型: $board\n可用的板型: $(echo "$all_board_names" | tr '\n' ', ')"
      fi
    done
  else
    # 生成所有板型
    while IFS= read -r name; do
      boards_to_generate+=("$name")
    done <<< "$all_board_names"
  fi

  # 创建输出目录
  mkdir -p "$output_dir"

  log_info "模板文件: $template_file"
  log_info "板型定义: $boards_file"
  log_info "输出目录: $output_dir"
  log_info "待生成板型: ${boards_to_generate[*]}"
  echo ""

  local count=0
  for board in "${boards_to_generate[@]}"; do
    local description
    description="$(jq -r --arg b "$board" '.boards[$b].description // "无描述"' "$boards_file")"

    log_info "正在生成: ${BOLD}${board}${NC} ($description)"

    # 提取该板型的变量
    local vars_json
    vars_json="$(jq --arg b "$board" '.boards[$b].variables' "$boards_file")"

    # 渲染模板
    local output_file="${output_dir}/${board}_config.json"
    render_template "$template_file" "$vars_json" > "$output_file"

    log_info "已生成: $output_file"
    ((count++))
  done

  echo ""
  log_info "${GREEN}批量生成完成！共生成 ${count} 个配置文件${NC}"
  echo ""
  echo "生成文件列表:"
  ls -la "${output_dir}"/*_config.json 2>/dev/null | awk '{print "  " $NF " (" $5 " bytes)"}'
}

# ── 交互式模式 ──────────────────────────────────────────────

generate_interactive() {
  local template_file="$1"
  local output_dir="$2"

  [[ -f "$template_file" ]] || die "模板文件不存在: $template_file"

  echo ""
  echo -e "${CYAN}${BOLD}╔══════════════════════════════════════════╗${NC}"
  echo -e "${CYAN}${BOLD}║   嵌入式设备配置生成器 — 交互模式       ║${NC}"
  echo -e "${CYAN}${BOLD}╚══════════════════════════════════════════╝${NC}"
  echo ""

  # 从模板中提取所有 {{VAR}} 占位符
  local placeholders
  placeholders="$(grep -oE '\{\{[A-Z_0-9]+\}\}' "$template_file" | sort -u | sed 's/[{}]//g')"

  if [[ -z "$placeholders" ]]; then
    die "模板中未发现 {{VAR}} 占位符"
  fi

  log_info "发现以下可配置变量:"
  echo ""
  local i=1
  while IFS= read -r var; do
    printf "  %2d. %s\n" "$i" "$var"
    ((i++))
  done <<< "$placeholders"
  echo ""

  # 逐个询问变量值
  declare -A user_vars
  while IFS= read -r var; do
    local default_val=""
    local prompt_text=""

    # 根据变量名给出合理的默认值提示
    case "$var" in
      DEVICE_NAME)         default_val="MyDevice";     prompt_text="设备名称" ;;
      BOARD_TYPE)          default_val="custom";       prompt_text="板型标识" ;;
      FIRMWARE_VERSION)    default_val="1.0.0";        prompt_text="固件版本" ;;
      CPU_CORES)           default_val="1";            prompt_text="CPU 核心数" ;;
      CPU_FREQ)            default_val="80";           prompt_text="CPU 频率 (MHz)" ;;
      FLASH_SIZE)          default_val="512";          prompt_text="Flash 大小 (KB)" ;;
      RAM_SIZE)            default_val="128";          prompt_text="RAM 大小 (KB)" ;;
      UART0_BAUD)          default_val="115200";       prompt_text="UART0 波特率" ;;
      UART0_TX_PIN)        default_val="GPIO1";        prompt_text="UART0 TX 引脚" ;;
      UART0_RX_PIN)        default_val="GPIO3";        prompt_text="UART0 RX 引脚" ;;
      UART1_BAUD)          default_val="9600";         prompt_text="UART1 波特率" ;;
      UART1_TX_PIN)        default_val="GPIO17";       prompt_text="UART1 TX 引脚" ;;
      UART1_RX_PIN)        default_val="GPIO16";       prompt_text="UART1 RX 引脚" ;;
      UART1_ENABLED)       default_val="true";         prompt_text="UART1 是否启用 (true/false)" ;;
      SPI_CLK_PIN)         default_val="GPIO14";       prompt_text="SPI CLK 引脚" ;;
      SPI_MOSI_PIN)        default_val="GPIO13";       prompt_text="SPI MOSI 引脚" ;;
      SPI_MISO_PIN)        default_val="GPIO12";       prompt_text="SPI MISO 引脚" ;;
      SPI_CS_PIN)          default_val="GPIO15";       prompt_text="SPI CS 引脚" ;;
      SPI_SPEED)           default_val="10";           prompt_text="SPI 最大速率 (MHz)" ;;
      I2C_SDA_PIN)         default_val="GPIO4";        prompt_text="I2C SDA 引脚" ;;
      I2C_SCL_PIN)         default_val="GPIO5";        prompt_text="I2C SCL 引脚" ;;
      I2C_SPEED)           default_val="400";          prompt_text="I2C 速率 (kHz)" ;;
      LED_PIN)             default_val="GPIO2";        prompt_text="LED 引脚" ;;
      BUTTON_PIN)          default_val="GPIO0";        prompt_text="按键引脚" ;;
      DEBUG_PIN)           default_val="GPIO16";       prompt_text="调试引脚" ;;
      POWER_VOLTAGE)       default_val="3300";         prompt_text="供电电压 (mV)" ;;
      SLEEP_MODE)          default_val="deep_sleep";   prompt_text="休眠模式 (none/light_sleep/modem_sleep/deep_sleep)" ;;
      WATCHDOG_TIMEOUT)    default_val="5000";         prompt_text="看门狗超时 (ms)" ;;
      MAC_ADDRESS)         default_val="00:00:00:00:00:00"; prompt_text="MAC 地址" ;;
      IP_MODE)             default_val="dhcp";         prompt_text="IP 模式 (dhcp/static)" ;;
      MQTT_BROKER)         default_val="192.168.1.1";  prompt_text="MQTT Broker 地址" ;;
      MQTT_PORT)           default_val="1883";         prompt_text="MQTT 端口" ;;
      *)                   default_val="";             prompt_text="$var" ;;
    esac

    local input
    read -rp "  ${prompt_text} [${default_val}]: " input
    user_vars["$var"]="${input:-$default_val}"
  done <<< "$placeholders"

  echo ""

  # 构建 JSON 变量对象
  local vars_json="{}"
  for var in "${!user_vars[@]}"; do
    vars_json="$(echo "$vars_json" | jq --arg k "$var" --arg v "${user_vars[$var]}" '. + {($k): $v}')"
  done

  # 询问输出文件名
  local board_name
  read -rp "  输出文件标识名 [custom_board]: " board_name
  board_name="${board_name:-custom_board}"

  mkdir -p "$output_dir"

  local output_file="${output_dir}/${board_name}_config.json"
  render_template "$template_file" "$vars_json" > "$output_file"

  echo ""
  log_info "${GREEN}配置文件已生成: ${output_file}${NC}"
  echo ""
  echo "── 生成内容预览 ──"
  cat "$output_file"
}

# ── 验证生成的配置文件 ──────────────────────────────────────

validate_output() {
  local output_dir="$1"
  local errors=0

  log_info "验证输出目录中的配置文件..."

  for f in "${output_dir}"/*_config.json; do
    [[ -f "$f" ]] || continue
    if jq empty "$f" 2>/dev/null; then
      log_info "  ✓ $(basename "$f") — 合法 JSON"
    else
      log_error "  ✗ $(basename "$f") — JSON 格式错误"
      ((errors++))
    fi
  done

  if (( errors > 0 )); then
    log_warn "有 ${errors} 个文件格式异常，请检查模板和变量定义"
    return 1
  fi
  return 0
}

# ── 参数解析 ────────────────────────────────────────────────

main() {
  local template_file="${SCRIPT_DIR}/template.json"
  local boards_file="${SCRIPT_DIR}/boards.json"
  local output_dir="./output"
  local interactive=false
  local selected_boards=()

  while getopts "t:b:o:n:ih" opt; do
    case "$opt" in
      t) template_file="$OPTARG" ;;
      b) boards_file="$OPTARG" ;;
      o) output_dir="$OPTARG" ;;
      n) selected_boards+=("$OPTARG") ;;
      i) interactive=true ;;
      h) usage ;;
      *) usage ;;
    esac
  done

  check_deps

  echo ""
  echo -e "${CYAN}${BOLD}╔══════════════════════════════════════════╗${NC}"
  echo -e "${CYAN}${BOLD}║   嵌入式设备配置文件批量生成器          ║${NC}"
  echo -e "${CYAN}${BOLD}╚══════════════════════════════════════════╝${NC}"
  echo ""

  if [[ "$interactive" == true ]]; then
    generate_interactive "$template_file" "$output_dir"
  else
    if (( ${#selected_boards[@]} > 0 )); then
      generate_from_boards "$template_file" "$boards_file" "$output_dir" "${selected_boards[@]}"
    else
      generate_from_boards "$template_file" "$boards_file" "$output_dir"
    fi
  fi

  # 验证输出
  if [[ -d "$output_dir" ]]; then
    echo ""
    validate_output "$output_dir"
  fi

  echo ""
}

main "$@"
