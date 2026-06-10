#!/usr/bin/env bash
#
# config_generator.sh - 嵌入式设备配置文件批量生成工具
#
# 解析JSON配置模板，根据板型定义文件中的变量值，
# 批量生成不同板型的配置文件。
#
# 用法:
#   ./config_generator.sh -t <模板文件> -b <板型定义文件> -o <输出目录>
#   ./config_generator.sh -t <模板文件> -i -o <输出目录>     # 交互模式
#   ./config_generator.sh -t <模板文件> -b <板型定义> -v KEY=VAL -o <输出目录>
#

set -euo pipefail

# ──────────────────────────────────────────────
# 默认值
# ──────────────────────────────────────────────
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
TEMPLATE_FILE=""
BOARDS_FILE=""
OUTPUT_DIR=""
INTERACTIVE=false
declare -a OVERRIDES=()

# ──────────────────────────────────────────────
# 帮助信息
# ──────────────────────────────────────────────
usage() {
    cat <<'EOF'
用法: config_generator.sh [选项]

选项:
  -t <文件>       JSON配置模板文件路径 (必需)
  -b <文件>       板型定义JSON文件路径 (批量模式必需)
  -o <目录>       输出目录路径 (必需)
  -v KEY=VALUE    覆盖/设置变量值 (可多次使用)
  -i              交互模式: 提示输入每个变量的值
  -h              显示帮助信息

示例:
  # 批量生成所有板型配置
  ./config_generator.sh -t template.json -b boards.json -o ./output

  # 交互模式 (手动输入变量值)
  ./config_generator.sh -t template.json -i -o ./output

  # 批量生成并覆盖特定变量
  ./config_generator.sh -t template.json -b boards.json -v UART_BAUDRATE=9600 -o ./output

模板格式:
  模板文件为标准JSON，使用 {{变量名}} 作为占位符。
  例如: "baudrate": {{UART_BAUDRATE}}, "port": "{{UART_PORT}}"

板型定义格式:
  {
    "boards": [
      { "BOARD_NAME": "STM32F103", "UART_BAUDRATE": 115200, ... },
      { "BOARD_NAME": "ESP32", "UART_BAUDRATE": 921600, ... }
    ]
  }
EOF
    exit 0
}

# ──────────────────────────────────────────────
# 日志函数
# ──────────────────────────────────────────────
log_info()  { echo "[INFO]  $*"; }
log_warn()  { echo "[WARN]  $*" >&2; }
log_error() { echo "[ERROR] $*" >&2; }

# ──────────────────────────────────────────────
# 检查依赖
# ──────────────────────────────────────────────
check_dependencies() {
    if ! command -v jq &>/dev/null; then
        log_error "缺少依赖: jq (JSON处理工具)"
        log_error "安装方法:"
        log_error "  macOS:  brew install jq"
        log_error "  Ubuntu: sudo apt-get install jq"
        log_error "  CentOS: sudo yum install jq"
        exit 1
    fi
}

# ──────────────────────────────────────────────
# 从模板中提取所有占位符变量名
# ──────────────────────────────────────────────
extract_placeholders() {
    local template_file="$1"
    grep -oE '\{\{[A-Za-z_][A-Za-z0-9_]*\}\}' "$template_file" \
        | sed 's/{{//g; s/}}//g' \
        | sort -u
}

# ──────────────────────────────────────────────
# 替换模板中的占位符，生成配置内容
#   $1: 模板文件路径
#   其余参数: KEY=VALUE 对
# ──────────────────────────────────────────────
render_template() {
    local template_file="$1"
    shift
    local content
    content="$(cat "$template_file")"

    for kv in "$@"; do
        local key="${kv%%=*}"
        local value="${kv#*=}"
        # 使用分隔符 | 避免值中包含 / 导致 sed 出错
        # 同时转义 value 中的 & 和 \ 等 sed 特殊字符
        local escaped_value
        escaped_value="$(printf '%s' "$value" | sed 's/[&\\/]/\\&/g')"
        content="$(printf '%s' "$content" | sed "s|{{${key}}}|${escaped_value}|g")"
    done

    printf '%s\n' "$content"
}

# ──────────────────────────────────────────────
# 验证生成的配置是否为合法JSON
# ──────────────────────────────────────────────
validate_json() {
    local content="$1"
    local label="$2"
    if ! printf '%s' "$content" | jq . &>/dev/null; then
        log_warn "生成的配置 [${label}] 不是合法JSON，可能有未替换的占位符"
        return 1
    fi
    return 0
}

# ──────────────────────────────────────────────
# 检查未替换的占位符
# ──────────────────────────────────────────────
check_unreplaced() {
    local content="$1"
    local label="$2"
    local unreplaced
    unreplaced="$(printf '%s' "$content" | grep -oE '\{\{[A-Za-z_][A-Za-z0-9_]*\}\}' | sort -u || true)"
    if [[ -n "$unreplaced" ]]; then
        log_warn "配置 [${label}] 中存在未替换的占位符:"
        printf '%s\n' "$unreplaced" | while read -r var; do
            log_warn "  - $var"
        done
        return 1
    fi
    return 0
}

# ──────────────────────────────────────────────
# 批量模式: 读取板型定义，逐个生成配置
# ──────────────────────────────────────────────
batch_generate() {
    local template_file="$1"
    local boards_file="$2"
    local output_dir="$3"
    shift 3
    local -a extra_overrides=()
    [[ $# -gt 0 ]] && extra_overrides=("$@")

    # 验证板型定义文件格式
    if ! jq -e '.boards' "$boards_file" &>/dev/null; then
        log_error "板型定义文件格式错误: 缺少 'boards' 数组"
        exit 1
    fi

    local board_count
    board_count="$(jq '.boards | length' "$boards_file")"

    if [[ "$board_count" -eq 0 ]]; then
        log_warn "板型定义文件中没有板型配置"
        exit 0
    fi

    log_info "模板文件: $template_file"
    log_info "板型定义: $boards_file"
    log_info "输出目录: $output_dir"
    log_info "共 ${board_count} 个板型"
    echo "────────────────────────────────────"

    local success_count=0
    local fail_count=0

    for ((i = 0; i < board_count; i++)); do
        # 提取该板型的所有键值对
        local -a kv_pairs=()
        local board_name=""

        while IFS='=' read -r key value; do
            kv_pairs+=("${key}=${value}")
            if [[ "$key" == "BOARD_NAME" ]]; then
                board_name="$value"
            fi
        done < <(jq -r ".boards[$i] | to_entries[] | \"\(.key)=\(.value)\"" "$boards_file")

        # 应用命令行覆盖
        for ov in ${extra_overrides[@]+"${extra_overrides[@]}"}; do
            local ov_key="${ov%%=*}"
            # 移除已有的同名键，然后添加覆盖值
            local -a new_pairs=()
            for p in "${kv_pairs[@]}"; do
                if [[ "${p%%=*}" != "$ov_key" ]]; then
                    new_pairs+=("$p")
                fi
            done
            new_pairs+=("$ov")
            kv_pairs=("${new_pairs[@]}")
        done

        # 确定输出文件名
        if [[ -z "$board_name" ]]; then
            board_name="board_${i}"
        fi
        local output_file="${output_dir}/config_${board_name}.json"

        # 渲染模板
        local rendered
        rendered="$(render_template "$template_file" "${kv_pairs[@]}")"

        # 检查并输出
        local has_warning=false
        if ! check_unreplaced "$rendered" "$board_name"; then
            has_warning=true
        fi

        if validate_json "$rendered" "$board_name"; then
            # 格式化JSON输出
            printf '%s' "$rendered" | jq . > "$output_file"
        else
            # 即使不是合法JSON也写入，方便用户排查
            printf '%s\n' "$rendered" > "$output_file"
            has_warning=true
        fi

        if [[ "$has_warning" == true ]]; then
            log_warn "已生成 (有警告): $output_file"
            ((fail_count++))
        else
            log_info "已生成: $output_file"
            ((success_count++))
        fi
    done

    echo "────────────────────────────────────"
    log_info "生成完成: 成功 ${success_count}, 警告 ${fail_count}, 共 ${board_count}"
}

# ──────────────────────────────────────────────
# 交互模式: 提示用户输入每个变量值
# ──────────────────────────────────────────────
interactive_generate() {
    local template_file="$1"
    local output_dir="$2"
    shift 2
    local -a extra_overrides=()
    [[ $# -gt 0 ]] && extra_overrides=("$@")

    log_info "交互模式 - 请为模板中的每个变量输入值"
    echo "────────────────────────────────────"

    # 提取占位符
    local -a placeholders=()
    while IFS= read -r var; do
        placeholders+=("$var")
    done < <(extract_placeholders "$template_file")

    if [[ ${#placeholders[@]} -eq 0 ]]; then
        log_warn "模板中未找到占位符 (格式: {{变量名}})"
        exit 1
    fi

    log_info "模板中包含 ${#placeholders[@]} 个变量:"
    for var in "${placeholders[@]}"; do
        echo "  - ${var}"
    done
    echo ""

    # 收集用户输入
    local -a kv_pairs=()
    local board_name=""

    for var in "${placeholders[@]}"; do
        # 检查是否有命令行覆盖
        local overridden=false
        for ov in ${extra_overrides[@]+"${extra_overrides[@]}"}; do
            if [[ "${ov%%=*}" == "$var" ]]; then
                local ov_val="${ov#*=}"
                log_info "${var} = ${ov_val} (命令行覆盖)"
                kv_pairs+=("${var}=${ov_val}")
                overridden=true
                if [[ "$var" == "BOARD_NAME" ]]; then
                    board_name="$ov_val"
                fi
                break
            fi
        done

        if [[ "$overridden" == false ]]; then
            printf "请输入 %s 的值: " "$var"
            read -r user_value
            if [[ -z "$user_value" ]]; then
                log_warn "变量 ${var} 值为空，将保留占位符"
            else
                kv_pairs+=("${var}=${user_value}")
                if [[ "$var" == "BOARD_NAME" ]]; then
                    board_name="$user_value"
                fi
            fi
        fi
    done

    # 确定输出文件名
    if [[ -z "$board_name" ]]; then
        board_name="custom"
    fi
    local output_file="${output_dir}/config_${board_name}.json"

    echo ""
    log_info "正在生成配置文件..."

    # 渲染模板
    local rendered
    rendered="$(render_template "$template_file" "${kv_pairs[@]}")"

    # 检查并输出
    check_unreplaced "$rendered" "$board_name" || true

    if validate_json "$rendered" "$board_name"; then
        printf '%s' "$rendered" | jq . > "$output_file"
    else
        printf '%s\n' "$rendered" > "$output_file"
    fi

    echo "────────────────────────────────────"
    log_info "已生成: $output_file"
}

# ──────────────────────────────────────────────
# 解析命令行参数
# ──────────────────────────────────────────────
parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -t)
                TEMPLATE_FILE="$2"
                shift 2
                ;;
            -b)
                BOARDS_FILE="$2"
                shift 2
                ;;
            -o)
                OUTPUT_DIR="$2"
                shift 2
                ;;
            -v)
                OVERRIDES+=("$2")
                shift 2
                ;;
            -i)
                INTERACTIVE=true
                shift
                ;;
            -h|--help)
                usage
                ;;
            *)
                log_error "未知参数: $1"
                echo "使用 -h 查看帮助" >&2
                exit 1
                ;;
        esac
    done
}

# ──────────────────────────────────────────────
# 参数校验
# ──────────────────────────────────────────────
validate_args() {
    if [[ -z "$TEMPLATE_FILE" ]]; then
        log_error "请使用 -t 指定模板文件"
        exit 1
    fi

    if [[ ! -f "$TEMPLATE_FILE" ]]; then
        log_error "模板文件不存在: $TEMPLATE_FILE"
        exit 1
    fi

    if [[ -z "$OUTPUT_DIR" ]]; then
        log_error "请使用 -o 指定输出目录"
        exit 1
    fi

    if [[ "$INTERACTIVE" == false && -z "$BOARDS_FILE" ]]; then
        log_error "批量模式下请使用 -b 指定板型定义文件，或使用 -i 进入交互模式"
        exit 1
    fi

    if [[ -n "$BOARDS_FILE" && ! -f "$BOARDS_FILE" ]]; then
        log_error "板型定义文件不存在: $BOARDS_FILE"
        exit 1
    fi

    # 创建输出目录
    mkdir -p "$OUTPUT_DIR"
}

# ──────────────────────────────────────────────
# 主函数
# ──────────────────────────────────────────────
main() {
    check_dependencies
    parse_args "$@"
    validate_args

    if [[ "$INTERACTIVE" == true ]]; then
        interactive_generate "$TEMPLATE_FILE" "$OUTPUT_DIR" ${OVERRIDES[@]+"${OVERRIDES[@]}"}
    else
        batch_generate "$TEMPLATE_FILE" "$BOARDS_FILE" "$OUTPUT_DIR" ${OVERRIDES[@]+"${OVERRIDES[@]}"}
    fi
}

main "$@"
