#!/bin/ash
# Openwrt 兼容脚本 - 增强详细中文日志输出 (支持钉钉错误通知/多项目管理/按需延迟测速)
# 手动启动: /bin/ash /root/update_service/update_service.sh
# 清理回车符: tr -d '\r' < /root/update_service/update_service.sh > temp_script.sh && mv temp_script.sh /root/update_service/update_service.sh

# 获取脚本自身的绝对路径
SCRIPT_DIR=$(dirname "$0")

# ========================================================
# 核心配置区 (全局设定与多项目列表)
# ========================================================

# --- 多项目配置区 ---
# 格式为: init.d 中注册的服务名称|项目绝对路径|项目类型(node/python)
# 每行配置一个项目，使用竖线 | 分隔
# 例：
# bangumi-syncer|/root/Bangumi-syncer|python
# danmu_api|/root/danmu_api|node
PROJECTS_CONFIG="
danmu_api|/root/danmu_api|node
"

# --- 基础配置区 ---
LOG_FILE="$SCRIPT_DIR/update_log.txt"  # 日志输出文件（脚本位置）
STASH_MESSAGE="部署定制化自动暂存"         # 暂存信息
MAX_LOG_LINES=1000                     # 日志文件最大允许行数

# --- 钉钉通知配置 ---
DINGTALK_PROXY_URL=""
ENABLE_DINGTALK_NOTIFY=0  # 1=启用, 0=禁用
NOTIFY_TIMEOUT=5          # 通知发送超时时间（秒）

# --- 网络代理配置区 ---
PROXY_LIST="http:192.168.8.234:28235,socks5:192.168.8.231:2080,http:192.168.8.105:28235"
PROXY_TIMEOUT=3

# --- 内置 Github Proxy 线路 ---
BUILTIN_GH_PROXIES="https://gh-proxy.org,https://hk.gh-proxy.org,https://cdn.gh-proxy.org,https://edgeone.gh-proxy.org"
BUILTIN_TEST_TARGET="https://raw.githubusercontent.com/wan0ge/wan0ge/refs/heads/master/README.md"


# ========================================================
# 函数定义区
# ========================================================

# 时间本地化函数 (中国标准时间 CST)
get_cst_time() {
    # 强制使用 UTC+8 输出标准中文时间
    TZ='CST-8' date '+%Y年%m月%d日 %H:%M:%S'
}
get_cst_weekday() {
    local wk=$(TZ='CST-8' date '+%w')
    case "$wk" in
        0) echo "星期日" ;;
        1) echo "星期一" ;;
        2) echo "星期二" ;;
        3) echo "星期三" ;;
        4) echo "星期四" ;;
        5) echo "星期五" ;;
        6) echo "星期六" ;;
    esac
}

# 钉钉通知模块
send_dingtalk_notification() {
    # 参数: $1 = 标题, $2 = 消息内容
    local title="$1"
    local message="$2"

    # 检查是否启用通知
    if [ "$ENABLE_DINGTALK_NOTIFY" -ne 1 ]; then return 0; fi
    # 检查 curl 是否可用
    if ! command -v curl >/dev/null 2>&1; then
        echo "警告: curl 命令不可用，无法发送钉钉通知。" >> $LOG_FILE
        return 1
    fi

    # 对消息内容进行 JSON 转义处理
    local escaped_message=$(echo "$message" | sed 's/\\/\\\\/g' | sed 's/"/\\"/g' | sed ':a;N;$!ba;s/\n/\\n/g')
    local escaped_title=$(echo "$title" | sed 's/\\/\\\\/g' | sed 's/"/\\"/g')

    # 构建 JSON 数据
    local json_data="{\"title\":\"${escaped_title}\",\"message\":\"${escaped_message}\"}"

    echo "正在发送钉钉通知: ${title}" >> $LOG_FILE
    echo "调试 - JSON 数据: $json_data" >> $LOG_FILE

    # 发送 POST 请求
    local response=$(curl -s -X POST "$DINGTALK_PROXY_URL" \
        -H "Content-Type: application/json" \
        -d "$json_data" \
        -m "$NOTIFY_TIMEOUT" 2>&1)

    local curl_status=$?
    if [ $curl_status -eq 0 ]; then
        echo "钉钉通知已发送。响应: $response" >> $LOG_FILE
        return 0
    else
        echo "钉钉通知发送失败 (curl 状态码: $curl_status)。" >> $LOG_FILE
        return 1
    fi
}

# 日志清理模块
clean_log_file() {
    if [ -f "$LOG_FILE" ]; then
        CURRENT_LINES=$(wc -l < "$LOG_FILE")
        if [ "$CURRENT_LINES" -gt "$MAX_LOG_LINES" ]; then
            echo "警告：日志文件 '$LOG_FILE' 已超过 $MAX_LOG_LINES 行 (当前 $CURRENT_LINES 行)。"
            echo "正在进行截断，保留最新的 $MAX_LOG_LINES 行..."
            tail -n "$MAX_LOG_LINES" "$LOG_FILE" > "$LOG_FILE.tmp" 2>&1
            if [ $? -eq 0 ]; then
                mv "$LOG_FILE.tmp" "$LOG_FILE" 2>&1
                echo "日志文件清理完成。"
            else
                echo "错误：tail 截断失败。可能是因为文件过大或 BusyBox 限制。跳过清理。"
                rm -f "$LOG_FILE.tmp"
            fi
        fi
    fi
}

# 用户自定义代理按需测速模块
test_user_proxies_on_demand() {
    echo ">> 内置线路拉取失败，触发备用自定义代理线路测速... ($(get_cst_time))" >> $LOG_FILE
    OLD_IFS=$IFS
    AVAILABLE_USER=""
    IFS=','
    for PROXY_ENTRY in $PROXY_LIST; do
        IFS=$OLD_IFS
        if [ -z "$PROXY_ENTRY" ]; then IFS=','; continue; fi

        PROXY_TYPE=$(echo "$PROXY_ENTRY" | cut -d: -f1)
        PROXY_HOST=$(echo "$PROXY_ENTRY" | cut -d: -f2)
        PROXY_PORT=$(echo "$PROXY_ENTRY" | cut -d: -f3)

        if [ -z "$PROXY_TYPE" ] || [ -z "$PROXY_HOST" ] || [ -z "$PROXY_PORT" ]; then IFS=','; continue; fi

        PROXY_URL="${PROXY_HOST}:${PROXY_PORT}"
        RESULT=$(curl --proxy "${PROXY_TYPE}://${PROXY_URL}" -s -w "%{http_code}:%{time_total}" -o /dev/null -m $PROXY_TIMEOUT "https://github.com" 2>/dev/null)
        HTTP_CODE=$(echo "$RESULT" | cut -d: -f1)
        TIME_TOTAL=$(echo "$RESULT" | cut -d: -f2)

        if [ "$HTTP_CODE" = "200" ] || [ "$HTTP_CODE" = "301" ] || [ "$HTTP_CODE" = "302" ]; then
            echo "  ✓ [可用] ${PROXY_TYPE}://${PROXY_URL} (延迟: ${TIME_TOTAL}s)" >> $LOG_FILE
            AVAILABLE_USER="${AVAILABLE_USER}${TIME_TOTAL} httpproxy ${PROXY_TYPE}://${PROXY_URL}\n"
        else
            echo "  ✗ [不可用] ${PROXY_TYPE}://${PROXY_URL} (HTTP $HTTP_CODE)" >> $LOG_FILE
        fi
        IFS=','
    done
    IFS=$OLD_IFS

    SORTED_USER=$(printf "%b" "$AVAILABLE_USER" | grep -v "^$" | sort -n)
    BEST_USER_1=$(echo "$SORTED_USER" | sed -n '1p')

    if [ -n "$BEST_USER_1" ]; then 
        GLOBAL_USER_TRY_LIST="${GLOBAL_USER_TRY_LIST}${BEST_USER_1}\n"
        echo ">> 提取最优用户节点加入回退队列。" >> $LOG_FILE
    else
        echo ">> 无可用用户节点。" >> $LOG_FILE
    fi
    USER_PROXIES_TESTED=1
}

# 执行 Git 拉取的公共逻辑模块
execute_pull_attempt() {
    local PROXY_METHOD="$1"
    local PROXY_VAL="$2"

    git config --local --unset http.proxy 2>/dev/null
    git config --local --unset https.proxy 2>/dev/null

    if [ "$PROXY_METHOD" = "ghproxy" ]; then
        PULL_TARGET="${PROXY_VAL}/${ORIGIN_URL}"
        echo ">>> 正在通过内置 Github Proxy 拉取: $PROXY_VAL... (超时: 10秒)" >> $LOG_FILE
        PULL_OUTPUT=$(timeout 10 git pull --ff-only "$PULL_TARGET" main 2>&1)
        PULL_STATUS=$?
        USED_MSG="内置代理 ($PROXY_VAL)"
    elif [ "$PROXY_METHOD" = "httpproxy" ]; then
        echo ">>> 正在通过用户自定义代理拉取: $PROXY_VAL... (超时: 10秒)" >> $LOG_FILE
        git config --local http.proxy "$PROXY_VAL"
        git config --local https.proxy "$PROXY_VAL"
        PULL_OUTPUT=$(timeout 10 git pull --ff-only origin main 2>&1)
        PULL_STATUS=$?
        USED_MSG="自定义代理 ($PROXY_VAL)"
    else
        echo ">>> 正在尝试直连拉取... (超时: 10秒)" >> $LOG_FILE
        PULL_OUTPUT=$(timeout 10 git pull --ff-only origin main 2>&1)
        PULL_STATUS=$?
        USED_MSG="直连 (无代理)"
    fi

    echo "$PULL_OUTPUT" >> $LOG_FILE

    POST_PULL_HEAD=$(git rev-parse HEAD)
    WORKING_TREE_CLEAN=1
    if ! git diff-index --quiet HEAD -- 2>/dev/null; then
        if git status --porcelain | grep -qE '^UU'; then
            WORKING_TREE_CLEAN=0
        fi
    fi

    if [ $PULL_STATUS -eq 0 ]; then
        PULL_ACTUALLY_SUCCEEDED=1
        echo "✓ Git pull ($USED_MSG) 正常完成。" >> $LOG_FILE
    elif [ $PULL_STATUS -eq 124 ]; then
        if [ "$PRE_PULL_HEAD_BEFORE" != "$POST_PULL_HEAD" ] && [ "$WORKING_TREE_CLEAN" -eq 1 ]; then
            PULL_ACTUALLY_SUCCEEDED=1
            echo "⚠ Git pull ($USED_MSG) 触发了超时机制，但检测到 HEAD 已成功更新且工作区干净。" >> $LOG_FILE
            echo "判定为: Pull 实际已完成，继续后续流程。" >> $LOG_FILE
        else
            echo "✗ Git pull ($USED_MSG) 超时且未完成更新。" >> $LOG_FILE
        fi
    else
        echo "✗ Git pull ($USED_MSG) 失败，状态码: $PULL_STATUS" >> $LOG_FILE
    fi
}


# ========================================================
# 脚本主执行流程
# ========================================================

clean_log_file

if [ -s "$LOG_FILE" ]; then
    echo -e "\n\n\n" >> $LOG_FILE
fi
echo "--- $(get_cst_time) $(get_cst_weekday) ---" >> $LOG_FILE
echo "========================================================" >> $LOG_FILE
echo "启动批量自动更新任务中枢 ..." >> $LOG_FILE

# 0. 全局检测内置代理可用性
echo "--------------------------------------------------------" >> $LOG_FILE
echo "【全局步骤: 检测内置代理可用性】 ($(get_cst_time))" >> $LOG_FILE

OLD_IFS=$IFS
AVAILABLE_BUILTIN=""
GLOBAL_USER_TRY_LIST=""
USER_PROXIES_TESTED=0

echo ">> 开始测试内置 Github Proxy 线路..." >> $LOG_FILE
IFS=','
for gh_proxy in $BUILTIN_GH_PROXIES; do
    IFS=$OLD_IFS
    TEST_URL="${gh_proxy}/${BUILTIN_TEST_TARGET}"
    RESULT=$(curl -s -w "%{http_code}:%{time_total}" -o /dev/null -m $PROXY_TIMEOUT "$TEST_URL" 2>/dev/null)
    HTTP_CODE=$(echo "$RESULT" | cut -d: -f1)
    TIME_TOTAL=$(echo "$RESULT" | cut -d: -f2)

    if [ "$HTTP_CODE" = "200" ]; then
        echo "  ✓ [可用] $gh_proxy (延迟: ${TIME_TOTAL}s)" >> $LOG_FILE
        AVAILABLE_BUILTIN="${AVAILABLE_BUILTIN}${TIME_TOTAL} ghproxy ${gh_proxy}\n"
    else
        echo "  ✗ [不可用] $gh_proxy (HTTP $HTTP_CODE)" >> $LOG_FILE
    fi
done

SORTED_BUILTIN=$(printf "%b" "$AVAILABLE_BUILTIN" | grep -v "^$" | sort -n)
BEST_BUILTIN_1=$(echo "$SORTED_BUILTIN" | sed -n '1p')
BEST_BUILTIN_2=$(echo "$SORTED_BUILTIN" | sed -n '2p')

GLOBAL_BUILTIN_TRY_LIST=""
if [ -n "$BEST_BUILTIN_1" ]; then GLOBAL_BUILTIN_TRY_LIST="${GLOBAL_BUILTIN_TRY_LIST}${BEST_BUILTIN_1}\n"; fi
if [ -n "$BEST_BUILTIN_2" ]; then GLOBAL_BUILTIN_TRY_LIST="${GLOBAL_BUILTIN_TRY_LIST}${BEST_BUILTIN_2}\n"; fi

echo ">> 优先拉取队列构建完成。" >> $LOG_FILE

# ========================================================
# 开始遍历项目配置阵列
# ========================================================
for PROJECT_ENTRY in $PROJECTS_CONFIG; do
    if [ -z "$PROJECT_ENTRY" ]; then continue; fi

    # 提取多项目配置属性
    SERVICE_NAME=$(echo "$PROJECT_ENTRY" | cut -d'|' -f1)
    PROJECT_DIR=$(echo "$PROJECT_ENTRY" | cut -d'|' -f2)
    PROJECT_TYPE=$(echo "$PROJECT_ENTRY" | cut -d'|' -f3)
    NOTIFY_SOURCE="update_${SERVICE_NAME}"

    # 初始化单项目核心变量
    PRE_PULL_HEAD=""
    NEED_RESTART=0
    CODE_WAS_UPDATED=0
    PACKAGE_JSON_CHANGED=0
    REQUIREMENTS_CHANGED=0
    STASHED_COUNT=0

    echo "========================================================" >> $LOG_FILE
    echo "【处理目标】服务：$SERVICE_NAME | 框架：$PROJECT_TYPE" >> $LOG_FILE

    # 1. 切换到项目根目录
    echo "【步骤 1: 准备工作】 ($(get_cst_time))" >> $LOG_FILE
    echo "切换到 Git 仓库目录：$PROJECT_DIR" >> $LOG_FILE
    cd $PROJECT_DIR >> $LOG_FILE 2>&1 || {
        ERROR_MSG="错误: 无法切换到项目目录 $PROJECT_DIR"
        echo "$ERROR_MSG" >> $LOG_FILE
        send_dingtalk_notification "自动更新失败" "${ERROR_MSG}

服务: $SERVICE_NAME
时间: $(get_cst_time)
来自: ${NOTIFY_SOURCE}"
        echo "已跳过该项目，继续处理下一个..." >> $LOG_FILE
        continue
    }
    PRE_PULL_HEAD=$(git rev-parse HEAD)

    # 获取当前项目的远程仓库URL
    ORIGIN_URL=$(git remote get-url origin 2>/dev/null)
    ORIGIN_URL=$(echo "$ORIGIN_URL" | sed 's|^git@github.com:|https://github.com/|')

    # 1.8. 检测未解决的合并冲突
    echo "--------------------------------------------------------" >> $LOG_FILE
    echo "【步骤 1.8: 检测合并冲突状态】 ($(get_cst_time))" >> $LOG_FILE

    UNMERGED_FILES=$(git diff --name-only --diff-filter=U 2>/dev/null)
    CONFLICT_MARKERS_FILES=""

    if [ -n "$UNMERGED_FILES" ]; then
        echo "检测到以下文件处于未合并状态:" >> $LOG_FILE
        echo "$UNMERGED_FILES" | sed 's/^/    - /' >> $LOG_FILE

        for file in $UNMERGED_FILES; do
            if [ -f "$file" ] && grep -q '^<<<<<<<\|^=======\|^>>>>>>>' "$file" 2>/dev/null; then
                CONFLICT_MARKERS_FILES="${CONFLICT_MARKERS_FILES}${file}\n"
            fi
        done

        if [ -n "$CONFLICT_MARKERS_FILES" ]; then
            ERROR_MSG="❌ 错误: 检测到未解决的合并冲突!

以下文件仍包含冲突标记（<<<<<<<, =======, >>>>>>>）:
$(echo -e "$CONFLICT_MARKERS_FILES" | sed 's/^/    ! /')"

            echo "$ERROR_MSG" >> $LOG_FILE
            send_dingtalk_notification "存在未解决的合并冲突" "${ERROR_MSG}

请手动编辑这些文件解决冲突，然后执行:
  git add <文件名>

服务: $SERVICE_NAME
时间: $(get_cst_time)
来自: ${NOTIFY_SOURCE}"

            echo "该项目更新已中止。跳过并继续处理下一个..." >> $LOG_FILE
            continue
        else
            echo "✓ 检测到冲突文件已手动编辑解决（无冲突标记），但尚未暂存。" >> $LOG_FILE
            echo "正在自动暂存这些已解决的冲突文件..." >> $LOG_FILE

            for file in $UNMERGED_FILES; do
                if [ -f "$file" ]; then
                    git add "$file" >> $LOG_FILE 2>&1
                    if [ $? -eq 0 ]; then
                        echo "    ✓ 已暂存: $file" >> $LOG_FILE
                    else
                        ERROR_MSG="❌ 错误: 无法暂存文件 $file"
                        echo "$ERROR_MSG" >> $LOG_FILE
                        send_dingtalk_notification "Git 暂存失败" "${ERROR_MSG}

服务: $SERVICE_NAME
时间: $(get_cst_time)
来自: ${NOTIFY_SOURCE}"
                        continue 2
                    fi
                fi
            done
            echo "已成功暂存所有已解决的冲突文件。继续执行更新流程..." >> $LOG_FILE
        fi
    else
        echo "✓ 未检测到合并冲突状态。" >> $LOG_FILE
    fi

    # 2. 检查并暂存本地修改
    echo "--------------------------------------------------------" >> $LOG_FILE
    echo "【步骤 2: 检查并暂存本地修改】 ($(get_cst_time))" >> $LOG_FILE
    MODIFIED_FILES=$(git status --porcelain | grep -E '^[M A D R C U]' | sed 's/^...//')

    if [ -n "$MODIFIED_FILES" ]; then
        echo "警告: 检测到以下本地修改，将进行暂存以避免冲突：" >> $LOG_FILE
        echo "$MODIFIED_FILES" | sed 's/^/    - /' >> $LOG_FILE

        git stash push -u -m "$STASH_MESSAGE" >> $LOG_FILE 2>&1

        if [ $? -ne 0 ]; then
            ERROR_MSG="错误: Git 暂存失败。更新已中止。"
            echo "$ERROR_MSG" >> $LOG_FILE
            send_dingtalk_notification "Git 暂存失败" "${ERROR_MSG}

服务: $SERVICE_NAME
时间: $(get_cst_time)
来自: ${NOTIFY_SOURCE}"
            continue
        fi
        echo "本地修改已成功暂存。" >> $LOG_FILE
        STASHED_COUNT=1
    else
        echo "未检测到本地修改。工作区干净。" >> $LOG_FILE
    fi

    # 3. 拉取最新代码
    echo "--------------------------------------------------------" >> $LOG_FILE
    echo "【步骤 3: 拉取最新代码】 ($(get_cst_time))" >> $LOG_FILE

    PRE_PULL_HEAD_BEFORE=$(git rev-parse HEAD)
    PULL_ACTUALLY_SUCCEEDED=0

    # 3.1 尝试内置线路拉取
    IFS='
'
    for TRY_ITEM in $(printf "%b" "$GLOBAL_BUILTIN_TRY_LIST" | grep -v "^$"); do
        IFS=$OLD_IFS
        PROXY_METHOD=$(echo "$TRY_ITEM" | awk '{print $2}')
        PROXY_VAL=$(echo "$TRY_ITEM" | awk '{print $3}')

        execute_pull_attempt "$PROXY_METHOD" "$PROXY_VAL"
        if [ $PULL_ACTUALLY_SUCCEEDED -eq 1 ]; then break; fi
        echo "--- 准备尝试下一个策略 ---" >> $LOG_FILE
    done
    IFS=$OLD_IFS

    # 3.2 尝试自定义线路拉取 (按需测速)
    if [ $PULL_ACTUALLY_SUCCEEDED -eq 0 ]; then
        if [ "$USER_PROXIES_TESTED" -eq 0 ]; then
            test_user_proxies_on_demand
        fi

        IFS='
'
        for TRY_ITEM in $(printf "%b" "$GLOBAL_USER_TRY_LIST" | grep -v "^$"); do
            IFS=$OLD_IFS
            PROXY_METHOD=$(echo "$TRY_ITEM" | awk '{print $2}')
            PROXY_VAL=$(echo "$TRY_ITEM" | awk '{print $3}')

            execute_pull_attempt "$PROXY_METHOD" "$PROXY_VAL"
            if [ $PULL_ACTUALLY_SUCCEEDED -eq 1 ]; then break; fi
            echo "--- 准备尝试下一个策略 ---" >> $LOG_FILE
        done
        IFS=$OLD_IFS
    fi

    # 3.3 尝试直连拉取
    if [ $PULL_ACTUALLY_SUCCEEDED -eq 0 ]; then
        execute_pull_attempt "direct" "direct"
    fi

    if [ $PULL_ACTUALLY_SUCCEEDED -eq 0 ]; then
        if [ $PULL_STATUS -eq 124 ]; then
            ERROR_MSG="❌ 严重错误: Git 拉取超时 (超过10秒) 且未成功完成更新。所有代理及直连均已尝试。"
            echo "$ERROR_MSG" >> $LOG_FILE
            send_dingtalk_notification "Git 拉取完全失败" "${ERROR_MSG}

服务: $SERVICE_NAME
时间: $(get_cst_time)
来自: ${NOTIFY_SOURCE}"
        else
            ERROR_MSG="❌ 严重错误: Git 拉取失败或发生冲突。所有代理及直连均已尝试。"
            echo "$ERROR_MSG" >> $LOG_FILE
            echo "详细输出: $PULL_OUTPUT" >> $LOG_FILE
            send_dingtalk_notification "Git 拉取完全失败" "${ERROR_MSG}
详情: $PULL_OUTPUT

服务: $SERVICE_NAME
时间: $(get_cst_time)
来自: ${NOTIFY_SOURCE}"
        fi

        echo "该项目重启已中止。错误详情已记录在日志中。" >> $LOG_FILE

        if [ "$STASHED_COUNT" -eq 1 ]; then
            echo "尝试还原已暂存的修改..." >> $LOG_FILE
            git stash pop >> $LOG_FILE 2>&1
            echo "已还原本地修改。" >> $LOG_FILE
        fi

        git config --local --unset http.proxy 2>/dev/null
        git config --local --unset https.proxy 2>/dev/null

        continue
    fi

    # 4. 检查更新文件列表
    CURRENT_PULL_HEAD=$(git rev-parse HEAD)
    if [ "$PRE_PULL_HEAD" != "$CURRENT_PULL_HEAD" ]; then
        echo "检测到代码更新。更新文件列表如下：" >> $LOG_FILE
        git diff --name-only "$PRE_PULL_HEAD" "$CURRENT_PULL_HEAD" | sed 's/^/    + /' >> $LOG_FILE

        CODE_WAS_UPDATED=1
        NEED_RESTART=1

        if [ "$PROJECT_TYPE" = "node" ]; then
            if git diff --name-only "$PRE_PULL_HEAD" "$CURRENT_PULL_HEAD" | grep -q "package.json"; then
                PACKAGE_JSON_CHANGED=1
                echo "检测到 package.json 文件变动。" >> $LOG_FILE
            fi
        elif [ "$PROJECT_TYPE" = "python" ]; then
            if git diff --name-only "$PRE_PULL_HEAD" "$CURRENT_PULL_HEAD" | grep -q "requirements.txt"; then
                REQUIREMENTS_CHANGED=1
                echo "检测到 requirements.txt 文件变动。" >> $LOG_FILE
            fi
        fi
    else
        echo "代码已是最新版本 (Already up to date)。" >> $LOG_FILE
    fi

    # 4.5. 清理代理配置
    echo "--------------------------------------------------------" >> $LOG_FILE
    echo "【步骤 4.5: 清理代理配置】 ($(get_cst_time))" >> $LOG_FILE
    git config --local --unset http.proxy 2>/dev/null
    git config --local --unset https.proxy 2>/dev/null
    echo "Git 操作完成，已强制清理本地代理配置确保无残留。" >> $LOG_FILE

    # 5. 重新应用本地修改 (Stash Pop)
    echo "--------------------------------------------------------" >> $LOG_FILE
    echo "【步骤 5: 还原本地定制化修改】 ($(get_cst_time))" >> $LOG_FILE
    if [ "$STASHED_COUNT" -eq 1 ]; then
        echo "应用已暂存的本地修改..." >> $LOG_FILE
        STASH_POP_OUTPUT=$(git stash pop 2>&1)
        POP_STATUS=$?

        if [ $POP_STATUS -ne 0 ]; then
            CONFLICT_FILES=$(git status --porcelain | grep -E '^UU' | sed 's/^UU //')

            echo "$STASH_POP_OUTPUT" >> $LOG_FILE
            echo "==========================================================" >> $LOG_FILE
            ERROR_MSG="🚨 警告: 暂存应用发生合并冲突！"
            echo "$ERROR_MSG" >> $LOG_FILE
            echo "冲突文件：" >> $LOG_FILE
            echo "$CONFLICT_FILES" | sed 's/^/    ! /' >> $LOG_FILE

            CONFLICT_LIST=$(echo "$CONFLICT_FILES" | awk '{print "  - "$0}')
            send_dingtalk_notification "Git 合并冲突" "🚨 警告: 暂存应用发生合并冲突！

【冲突文件】:
${CONFLICT_LIST}

⚠️ 请手动解决冲突并重启服务。

-----------------------
服务: $SERVICE_NAME
时间: $(get_cst_time)
来自: ${NOTIFY_SOURCE}"

            echo "请通过 FinalShell 连接，手动解决冲突 (git status/git diff)，然后手动重启服务。" >> $LOG_FILE
            echo "当前服务仍运行在旧代码上，更新已中止。" >> $LOG_FILE
            echo "==========================================================" >> $LOG_FILE
            continue
        fi
        echo "已成功还原并应用暂存的修改。" >> $LOG_FILE

        if [ "$CODE_WAS_UPDATED" -eq 1 ]; then
            NEED_RESTART=1
        else
            echo "（注：远程代码无更新，跳过对 NEED_RESTART 的设置。）" >> $LOG_FILE
        fi
    else
        echo "没有需要应用的暂存修改。" >> $LOG_FILE
    fi

    # 6. 安装依赖
    echo "--------------------------------------------------------" >> $LOG_FILE
    echo "【步骤 6: 检查并安装依赖】 ($(get_cst_time))" >> $LOG_FILE

    if [ "$PROJECT_TYPE" = "node" ]; then
        if [ "$PACKAGE_JSON_CHANGED" -eq 1 ]; then
            echo "检测到 package.json 变动，正在执行 npm install --production..." >> $LOG_FILE

            NPM_OUTPUT=$(npm install --production 2>&1)
            NPM_STATUS=$?
            echo "$NPM_OUTPUT" >> $LOG_FILE

            if [ $NPM_STATUS -ne 0 ]; then
                ERROR_MSG="错误: npm 依赖安装失败。服务重启已中止。"
                echo "$ERROR_MSG" >> $LOG_FILE
                send_dingtalk_notification "NPM 安装失败" "${ERROR_MSG}

详情: $NPM_OUTPUT

服务: $SERVICE_NAME
时间: $(get_cst_time)
来自: ${NOTIFY_SOURCE}"
                echo "请检查日志中的 npm 详情，手动解决问题。" >> $LOG_FILE
                continue
            fi
            echo "依赖检查与安装已完成。" >> $LOG_FILE
            NEED_RESTART=1
        elif [ "$CODE_WAS_UPDATED" -eq 1 ]; then
            echo "代码已更新但 package.json 未变动，跳过 npm install。" >> $LOG_FILE
        else
            echo "未检测到远程代码更新，跳过 npm install。" >> $LOG_FILE
        fi

    elif [ "$PROJECT_TYPE" = "python" ]; then
        if [ "$REQUIREMENTS_CHANGED" -eq 1 ]; then
            echo "检测到 requirements.txt 变动，正在直接执行 pip install -r requirements.txt ..." >> $LOG_FILE

            PIP_OUTPUT=$(pip install -r requirements.txt 2>&1)
            PIP_STATUS=$?
            echo "$PIP_OUTPUT" >> $LOG_FILE

            if [ $PIP_STATUS -ne 0 ]; then
                ERROR_MSG="错误: pip 依赖安装失败。服务重启已中止。"
                echo "$ERROR_MSG" >> $LOG_FILE
                send_dingtalk_notification "Pip 安装失败" "${ERROR_MSG}

详情: $PIP_OUTPUT

服务: $SERVICE_NAME
时间: $(get_cst_time)
来自: ${NOTIFY_SOURCE}"
                echo "请检查日志中的 pip 详情，手动解决问题。" >> $LOG_FILE
                continue
            fi
            echo "依赖检查与安装已完成。" >> $LOG_FILE
            NEED_RESTART=1
        elif [ "$CODE_WAS_UPDATED" -eq 1 ]; then
            echo "代码已更新但 requirements.txt 未变动，跳过 pip install。" >> $LOG_FILE
        else
            echo "未检测到远程代码更新，跳过 pip install。" >> $LOG_FILE
        fi
    fi

    # 7. 重启服务
    echo "--------------------------------------------------------" >> $LOG_FILE
    echo "【步骤 7: 重启服务】 ($(get_cst_time))" >> $LOG_FILE

    if [ "$PROJECT_TYPE" = "node" ]; then
        DEP_STATUS=$([ "$PACKAGE_JSON_CHANGED" -eq 1 ] && echo '已更新/安装' || echo '未变动')
    else
        DEP_STATUS=$([ "$REQUIREMENTS_CHANGED" -eq 1 ] && echo '已更新/安装' || echo '未变动')
    fi

    if [ "$NEED_RESTART" -eq 1 ]; then
        echo "检测到代码、配置或依赖发生变动，通过 init.d 重启服务..." >> $LOG_FILE
        /etc/init.d/$SERVICE_NAME restart >> $LOG_FILE 2>&1

        if [ $? -eq 0 ]; then
            echo "服务重启指令已发送。" >> $LOG_FILE

            send_dingtalk_notification "服务更新成功" "🎉 服务 **$SERVICE_NAME** 已成功更新并重启。

**更新详情:**
* 项目类型: $PROJECT_TYPE
* 代码状态: $([ "$CODE_WAS_UPDATED" -eq 1 ] && echo '已更新' || echo '未更新')
* 依赖状态: $DEP_STATUS
* 拉取通道: $USED_MSG

时间: $(get_cst_time)
来自: ${NOTIFY_SOURCE}"

        else
            ERROR_MSG="警告: 服务重启命令执行异常"
            echo "$ERROR_MSG" >> $LOG_FILE
            send_dingtalk_notification "服务重启异常" "${ERROR_MSG}

服务: $SERVICE_NAME
时间: $(get_cst_time)
来自: ${NOTIFY_SOURCE}"
        fi
    else
        echo "未检测到远程代码、依赖或配置变动，跳过服务重启。" >> $LOG_FILE
    fi

    echo ">> 项目 [$SERVICE_NAME] 处理完毕。" >> $LOG_FILE

done # 结束项目循环

echo "========================================================" >> $LOG_FILE
echo "全部多项目自动更新流程已完成。 ($(get_cst_time))" >> $LOG_FILE
echo "========================================================" >> $LOG_FILE
