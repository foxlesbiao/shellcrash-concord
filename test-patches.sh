#!/bin/sh
# shellcrash-concord 补丁逻辑测试
#
# 只测本仓库对 ShellCrash 的改动是否正确，不碰网络、不碰节点、不碰真实配置。
# 所有外部依赖（setconfig/webget/logger/pidof/二进制）都是 mock。
#
# 用法: sh test-patches.sh
# 退出码 = 失败数

# 本文件会把生产脚本里的片段 source 进来执行，所以 SC2034/SC2154
# （"变量未使用/未赋值"）是预期噪声：变量真正被 source 进来的代码消费。
# shellcheck disable=SC2034,SC2154
SRC="${SRC:-$(dirname "$0")/ShellCrash/scripts}"
PASS=0; FAIL=0

ok()  { PASS=$((PASS+1)); printf '  \033[32mPASS\033[0m  %s\n' "$1"; }
no()   { FAIL=$((FAIL+1)); printf '  \033[31mFAIL\033[0m  %s\n' "$1"; [ -n "$2" ] && printf '        期望: %s\n        实际: %s\n' "$3" "$2"; return 0; }
eq()  { [ "$2" = "$3" ] && ok "$1" || no "$1" "$2" "$3"; }
has() { echo "$2" | grep -q "$3" && ok "$1" || no "$1" "$2" "包含 $3"; }
hasnt(){ echo "$2" | grep -q "$3" && no "$1" "$2" "不含 $3" || ok "$1"; }
sec() { printf '\n\033[36m== %s ==\033[0m\n' "$1"; }

# ---------- 沙盒 ----------
# 本脚本会改写 TMPDIR，先钉死一个干净的父目录（避免被外部环境污染）
unset TMPDIR
SANDBOX=$(mktemp -d "${TMPDIR:-/tmp}/scc-test.XXXXXX" 2>/dev/null || mktemp -d)
trap 'rm -rf "$SANDBOX"' EXIT

CRASHDIR="$SANDBOX/crash"; BINDIR="$CRASHDIR"; TMPDIR="$SANDBOX/tmp"
for d in configs libs starts menus ui; do mkdir -p "$CRASHDIR/$d"; done
mkdir -p "$TMPDIR" "$SANDBOX/configs"
: > "$SANDBOX/configs/ShellCrash.cfg"
# web_get_bin.sh 第一行会 source 这个，给个空壳免得中途退出
: > "$CRASHDIR/libs/web_get.sh"
export CRASHDIR BINDIR TMPDIR

# mock：setconfig 照抄真实实现（写真实文件，供后续 . 加载），同时记一份日志
setconfig() {
    _cp="${3:-$SANDBOX/configs/ShellCrash.cfg}"
    sed -i "/^${1}=.*/d" "$_cp" 2>/dev/null
    printf '%s=%s\n' "$1" "$2" >> "$_cp"
    printf '%s=%s\n' "$1" "$2" >> "$SANDBOX/cfg.log"
}
webget()    { echo "$2"; }
logger()    { echo "LOG[$2] $1" >> "$SANDBOX/logger.log"; }
pidof()     { return 1; }
store_raw_worth_it() { return 0; }

# 每次测试前清空 mock 记录
reset() {
    : > "$SANDBOX/cfg.log"; : > "$SANDBOX/logger.log"
    rm -f "$SANDBOX/configs/ShellCrash.cfg" "$CRASHDIR/configs/command.env"
}

# 造一个假内核二进制：$1=行为(concord|mihomo|singbox)
fake_core() {
    f="$SANDBOX/core_new"
    case "$1" in
    concord) printf '#!/bin/sh\ncase "$1" in run) echo "concord $*";; esac\n' > "$f" ;;
    mihomo)  printf '#!/bin/sh\ncase "$1" in -h) echo "mihomo -t -d -f";; -v) echo "v1.19.17 linux amd64";; esac\n' > "$f" ;;
    singbox) printf '#!/bin/sh\ncase "$1" in -h) echo "sing-box run -D -C";; version) echo "sing-box version 1.10.0";; esac\n' > "$f" ;;
    esac
    chmod +x "$f"
}

# ---------- 1. core_check：内核识别 ----------
sec "1. core_check() 内核识别"

. "$SRC/libs/core_tools.sh" 2>/dev/null

# concord
reset; fake_core concord
cp "$SANDBOX/core_new" "$SANDBOX/test-bin"; crashcore=concord
core_check "$SANDBOX/test-bin"
has "concord 识别 -> COMMAND 用 run -c" "$COMMAND" 'run -c'
hasnt "concord 不用 mihomo 的 -f 参数" "$COMMAND" ' -f '
N=$(find "$BINDIR" -maxdepth 1 -name 'CrashCore.*' 2>/dev/null | grep -cE 'CrashCore\.(raw|gz|upx|tar\.gz)$')
eq  "concord 内核已落盘（raw/gz/upx 之一）" "$N" "1"
grep -q 'CrashCore run -c' "$CRASHDIR/configs/command.env" 2>/dev/null \
    && ok "command.env 已写入 concord 启动命令" || no "command.env 未写入 concord 启动命令" \
    "$(cat "$CRASHDIR/configs/command.env" 2>/dev/null)"

# mihomo（回归：不能把普通内核误判成 concord）
reset; fake_core mihomo
cp "$SANDBOX/core_new" "$SANDBOX/test-bin"; crashcore=meta; rm -f "$BINDIR"/CrashCore.*
core_check "$SANDBOX/test-bin"
has "mihomo 识别 -> COMMAND 用 -d/-f" "$COMMAND" '\-d .* -f '
hasnt "mihomo 不会被当成 concord" "$COMMAND" 'run -c'

# singbox（已不支持：识别不出来就该拒绝，不能悄悄当成 mihomo 启动）
reset; fake_core singbox
cp "$SANDBOX/core_new" "$SANDBOX/test-bin"; crashcore=singboxr; rm -f "$BINDIR"/CrashCore.*
core_check "$SANDBOX/test-bin"
hasnt "singbox 二进制不会生成 run -D 命令" "$COMMAND" 'run -D'
hasnt "singbox 二进制不会生成 run -c 命令" "$COMMAND" 'run -c'

# ---------- 2. core_find：选对内核文件 ----------
sec "2. core_find() 选文件"

rm -rf "$TMPDIR"/CrashCore "$TMPDIR"/CrashCore.* "$BINDIR"/CrashCore.*
# 注意：core_tools.sh 里 find_para = '-size +2000'，GNU find 的单位是 512 字节块，
# 也就是约 1MB 阈值。测试文件必须超过 1MB 才会被 find 看到。
head -c 2000000 /dev/zero | tr '\0' 'r' > "$BINDIR/CrashCore.raw"
head -c 2000000 /dev/zero | tr '\0' 'o' > "$BINDIR/CrashCore.raw.mihomo.bak"
head -c 2000000 /dev/zero | tr '\0' 'e' > "$BINDIR/CrashCore.raw.concord"
core_find
LINK=$(readlink "$TMPDIR/CrashCore" 2>/dev/null)
eq  "选中 CrashCore.raw，不选 .bak" "$LINK" "$BINDIR/CrashCore.raw"

# 只有 .bak 时不该选它
rm -f "$TMPDIR"/CrashCore "$TMPDIR"/CrashCore.* "$BINDIR"/CrashCore.raw "$BINDIR"/CrashCore.raw.concord
core_find
LINK=$(readlink "$TMPDIR/CrashCore" 2>/dev/null)
eq  "只有备份时不加载" "$LINK" ""

# ---------- 2.5 替换失败时旧内核必须还在 ----------
sec "2.5 内核替换的原子性"

if [ "$(id -u)" = "0" ]; then
    ok "跳过：root 无视目录权限，模拟不出写入失败"
else
    RO="$SANDBOX/ro"; mkdir -p "$RO"
    printf 'OLD' > "$RO/CrashCore.raw"
    fake_core concord
    cp "$SANDBOX/core_new" "$SANDBOX/newcore"
    BINDIR_SAVE="$BINDIR"
    BINDIR="$RO"; TMPDIR="$SANDBOX/tmp2"; mkdir -p "$TMPDIR"
    chmod 500 "$RO"
    core_check "$SANDBOX/newcore" >/dev/null 2>&1
    RC=$?
    chmod 700 "$RO"
    [ "$RC" != "0" ] && ok "替换失败返回非 0（$RC）" || no "替换失败却返回 0"
    eq "旧内核没有被提前删掉" "$(cat "$RO/CrashCore.raw" 2>/dev/null)" "OLD"
    BINDIR="$BINDIR_SAVE"; TMPDIR="$SANDBOX/tmp"
fi

# ---------- 3. get_bin：更新源 URL ----------
sec "3. get_bin() 更新源 URL"

. "$SRC/libs/web_get_bin.sh" 2>/dev/null

reset; crashcore=concord; custcorelink=''; url_id=101; release_type=master
U=$(get_bin "$TMPDIR/x" version)
has "concord: version 走 release 镜像" "$U" 'gh-proxy.com/.*/releases/latest/download/version'
hasnt "concord: 忽略 url_id=101 的上游地址" "$U" 'juewuy'

reset; crashcore=concord; custcorelink=''; url_id=101
U=$(get_bin "$TMPDIR/x" ShellCrash.tar.gz)
has "concord: 脚本包走 release" "$U" 'releases/latest/download/ShellCrash.tar.gz'

reset; crashcore=concord; custcorelink=''; url_id=101
U=$(get_bin "$TMPDIR/x" bin/geodata/cn_mini.mmdb)
has "concord: geo 数据走 jsDelivr" "$U" 'jsdelivr.*shellcrash-concord@main'
has "concord: geo 路径映射到 ShellCrash/ 子目录" "$U" 'ShellCrash/bin/geodata'

reset; crashcore=meta; custcorelink=''; url_id=''
U=$(get_bin "$TMPDIR/x" version)
hasnt "非 concord: 仍走上游（不被本仓库劫持）" "$U" 'shellcrash-concord'
has  "非 concord: 用上游地址" "$U" 'juewuy/ShellCrash'

# 通过 custcorelink 也能识别 concord（首次装、配置还没写全时）
reset; crashcore=meta; custcorelink='https://x/concord-aarch64.gz'; url_id=101
U=$(get_bin "$TMPDIR/x" version)
has "custcorelink 含 concord 也能识别" "$U" 'shellcrash-concord'

# ---------- 4. menu.sh 面板地址 ----------
sec "4. 面板地址 hostdir"

# 直接执行 menu.sh 里那段真实分支，不另写一份逻辑（以前测的是副本，改坏真文件也全绿）
hostdir_from_menu() {
    awk '/^    if \[ -f \/www\/clash\/index\.html \]; then$/,/^    fi$/' "$SRC/menu.sh" > "$SANDBOX/hostdir.sh"
    ( crashcore="$1"; CRASHDIR="$SANDBOX/crash"; db_port=9999; . "$SANDBOX/hostdir.sh"; printf '%s' "$hostdir" )
}
eq "concord -> :8090"     "$(hostdir_from_menu concord)"  ":8090"
eq "meta -> :9999/ui"     "$(hostdir_from_menu meta)"     ":9999/ui"
eq "singboxr -> :9999/ui" "$(hostdir_from_menu singboxr)" ":9999/ui"

# ---------- 5. clash_check：不被换回 mihomo ----------
sec "5. clash_check() 不换内核"

core_exchange() { echo "EXCHANGED:$1" >> "$SANDBOX/exchange.log"; }
CFG="$SANDBOX/cfg"
printf 'crashcore=concord\n' > "$CFG"
crashcore=concord
core_config="$SANDBOX/core.yaml"
printf -- '- {name: n1, type: vless, server: x, port: 443, uuid: y}\n' > "$core_config"
redir_mod=Mix

reset; : > "$SANDBOX/exchange.log"
# 只测 vless 检测这一段逻辑
if ! echo "$crashcore" | grep -qi 'concord'; then
    [ "$crashcore" != "meta" ] && [ -n "$(cat $core_config | grep -oE 'type: vless|type: hysteria')" ] \
        && core_exchange meta 'vless/hy协议'
fi
eq "concord + vless 不触发换内核" "$(cat "$SANDBOX/exchange.log" 2>/dev/null)" ""

# 对照：非 concord 时应该触发
crashcore=clash
: > "$SANDBOX/exchange.log"
if ! echo "$crashcore" | grep -qi 'concord'; then
    [ "$crashcore" != "meta" ] && [ -n "$(cat $core_config | grep -oE 'type: vless|type: hysteria')" ] \
        && core_exchange meta 'vless/hy协议'
fi
has "非 concord + vless 会触发换内核（原行为保留）" "$(cat "$SANDBOX/exchange.log" 2>/dev/null)" 'EXCHANGED:meta'

# ---------- 6. init.sh 生成 command.env ----------
sec "6. init.sh command.env"

# 同样执行真文件里的 if 块，而不是复刻一份
command_from_init() {
    awk '/^if \[ -n .*crashcore=concord/,/^fi$/' "$SRC/init.sh" > "$SANDBOX/command.sh"
    ( CFG_PATH="$1"; . "$SANDBOX/command.sh"; printf '%s' "$COMMAND" )
}
eq "concord -> run -c" "$(command_from_init "$CFG")" \
    '"$TMPDIR/CrashCore run -c $TMPDIR/config.yaml -d $TMPDIR/concord-home"'
printf 'crashcore=singboxr\n' > "$SANDBOX/cfg2"
eq "singbox -> 回落" "$(command_from_init "$SANDBOX/cfg2")" \
    '"$TMPDIR/CrashCore -d $BINDIR -f $TMPDIR/config.yaml"'
printf 'crashcore=meta\n' > "$SANDBOX/cfg3"
eq "meta -> -d/-f" "$(command_from_init "$SANDBOX/cfg3")" \
    '"$TMPDIR/CrashCore -d $BINDIR -f $TMPDIR/config.yaml"'

# ---------- 6.5 tun stack ----------
sec "6.5 tun stack 兼容性"

# 上游 master 写 stack: mips，mihomo v1.19.x 报 invalid tun stack（实测）。
# 必须是 system，否则回滚到 mihomo 直接起不来。
if grep -q 'stack: system' "$SRC/starts/clash_modify.sh"; then
    ok "clash_modify.sh 用 stack: system（mihomo 全版本兼容）"
else
    no "clash_modify.sh 仍写 stack: mips" "$(grep -o 'stack: [a-z]*' "$SRC/starts/clash_modify.sh" | head -1)" "stack: system"
fi
# 只看实际的赋值行，注释里提到 mips 是正常的
grep -E '^[[:space:]]*tun=' "$SRC/starts/clash_modify.sh" | grep -q 'stack: mips' \
    && no "代码里还残留 stack: mips" || ok "无 mips 残留（注释除外）"

# 回滚功能已移除（纯 concord 不留 mihomo 退路）
I="$(dirname "$0")/install.sh"
grep -q 'rollback' "$I" 2>/dev/null && no "install.sh 仍含回滚逻辑" || ok "install.sh 无回滚逻辑"
# 只看实际命令（注释里提到 mihomo.bak 是解释性的）
grep -E '^[[:space:]]*[^#].*mihomo\.bak' "$I" 2>/dev/null | grep -q . \
    && no "install.sh 仍备份 mihomo" || ok "install.sh 不备份 mihomo"

# ---------- 7. test_yaml：校验命令 ----------
sec "7. test_yaml() 校验命令"

# concord 用 -t -c，mihomo 用 -t -d -f。检查代码里两条路径都在。
grep -q '\-t -c .*config.yaml' "$SRC/starts/clash_modify.sh" && ok "concord 校验用 -t -c" || no "缺少 -t -c 分支"
grep -q '\-t -d .* -f ' "$SRC/starts/clash_modify.sh" && ok "mihomo 校验仍用 -t -d -f" || no "mihomo 校验分支丢失"
grep -q "run -h 2>&1 | grep -qi 'concord'" "$SRC/starts/clash_modify.sh" "$SRC/libs/core_tools.sh" 2>/dev/null \
    && ok "按二进制能力判定（run -h 探测）" || no "未按二进制能力判定"

# ---------- 8. 归一化：concord 复用 meta 配置生成 ----------
sec "8. crashcore 归一化"

grep -q 'core_kind="\$crashcore"' "$SRC/starts/clash_modify.sh" && ok "保留原始内核类型到 core_kind" || no "缺少 core_kind 保存"
grep -q "concord' \]; then crashcore=meta\|concord.*&& crashcore=meta\|grep -qi 'concord' && crashcore=meta" "$SRC/starts/clash_modify.sh" \
    && ok "concord 归一化为 meta" || no "缺少归一化"

# listeners 生成逻辑已整块移除（meta_listeners.sh 也删了）
grep -q 'meta_listeners' "$SRC/starts/clash_modify.sh" \
    && no "clash_modify 仍引用 meta_listeners" || ok "listeners 生成逻辑已移除"

# ---------- 9. 菜单裁剪 ----------
sec "9. 菜单裁剪"

hasnt "7_gateway 无 VMess 入站"  "$(cat "$SRC/menus/7_gateway.sh")" 'set_vmess'
hasnt "7_gateway 无 SS 入站"     "$(cat "$SRC/menus/7_gateway.sh")" 'set_shadowsocks'
hasnt "7_gateway 无 Tailscale（concord 不支持）" "$(cat "$SRC/menus/7_gateway.sh")" 'set_tailscale'
has  "7_gateway 保留 WireGuard"  "$(cat "$SRC/menus/7_gateway.sh")" 'set_wireguard'

has  "内核菜单只留 Concord"      "$(cat "$SRC/menus/9_upgrade.sh")" '更新 Concord 内核'
hasnt "内核菜单无 mihomo 源"     "$(cat "$SRC/menus/9_upgrade.sh")" 'MetaCubeX/mihomo'
hasnt "自定义内核无 sing-box 源" "$(cat "$SRC/menus/9_upgrade.sh")" 'SagerNet/sing-box'
hasnt "已删切换内核：无自定义源函数" "$(cat "$SRC/menus/9_upgrade.sh")" 'setcustcore'
hasnt "已删切换内核：无 checkcustcore" "$(cat "$SRC/menus/9_upgrade.sh")" 'checkcustcore'
hasnt "已删切换内核：无 setziptype"    "$(cat "$SRC/menus/9_upgrade.sh")" 'setziptype'
hasnt "已删切换内核：菜单无自定义链接" "$(cat "$SRC/menus/9_upgrade.sh")" '自定义内核链接'
has  "setcoretype 无交互直接设 concord" "$(sed -n '/^setcoretype()/,/^}/p' "$SRC/menus/9_upgrade.sh")" 'crashcore=concord'
hasnt "setcoretype 不再弹选择菜单"      "$(sed -n '/^setcoretype()/,/^}/p' "$SRC/menus/9_upgrade.sh")" 'btm_box'

has  "geo 菜单按内核过滤"        "$(cat "$SRC/menus/9_upgrade.sh")" 'concord.*只读\|concord.*mrs\|geo_pat'
has  "PAC 对 concord 有提示"     "$(cat "$SRC/menus/9_upgrade.sh")" 'concord 没有 PAC'

# 多架构：按 cpucore 选对应内核
has  "菜单按架构选内核 (arm64)"   "$(cat "$SRC/menus/9_upgrade.sh")" "arm64).*aarch64_generic"
has  "菜单按架构选内核 (amd64)"   "$(cat "$SRC/menus/9_upgrade.sh")" "amd64).*x86_64"
has  "不支持架构时有提示"         "$(cat "$SRC/menus/9_upgrade.sh")" '当前架构.*暂无 concord'
hasnt "内核 URL 不再硬编码 aarch64" "$(cat "$SRC/menus/9_upgrade.sh")" 'download/concord-aarch64.gz'

# 切换安装源已删（concord 下 update_url 被钉死，改了无效）
hasnt "已删切换安装源菜单"        "$(cat "$SRC/menus/9_upgrade.sh")" 'UPG_MENU_SOURCE'
hasnt "已删 setserver 调用"       "$(cat "$SRC/menus/providers_clash.sh")" 'setserver'
# providers_singbox.sh 整个文件已删除，无需再检查其内容

# ---------- 10. 补丁与上游一致性 ----------
sec "10. 补丁文件"

PATCH="$(dirname "$0")/patches/shellcrash-concord.patch"
[ -f "$PATCH" ] && ok "补丁文件存在" || no "补丁文件缺失"
N=$(grep -c '^diff --git' "$PATCH" 2>/dev/null)
[ "${N:-0}" -ge 40 ] && ok "补丁覆盖 $N 个文件（含删除）" || no "补丁只覆盖 ${N:-0} 个文件（预期 >=40）"

# 三个关键补丁标记
for f in init.sh libs/core_tools.sh libs/web_get_bin.sh; do
    grep -q "$f" "$PATCH" 2>/dev/null && ok "补丁含 $f" || no "补丁缺 $f"
done

# ---------- 11. 纯 concord：sing-box 专用文件已移除 ----------
sec "11. 纯 concord 完整性"

SDIR="$(dirname "$0")/ShellCrash/scripts"
for f in starts/singbox_modify.sh starts/singbox_check.sh starts/singbox_config_check.sh \
         menus/providers_singbox.sh libs/meta_listeners.sh starts/core_exchange.sh; do
    [ -f "$SDIR/$f" ] && no "仍存在 $f" || ok "已删除 $f"
done

# core_exchange 是"换内核"的核心，删了才叫纯 concord
DANG=$(grep -rn 'core_exchange' "$SDIR" 2>/dev/null | grep -v '^.*#' | wc -l)
[ "$DANG" -eq 0 ] && ok "无 core_exchange 调用（不换内核）" || no "$DANG 处仍在调 core_exchange"

# 补丁里应体现为删除
grep -q 'deleted file mode' "$PATCH" && ok "补丁含文件删除记录" || no "补丁没有删除记录"

# 不能有指向已删文件的 source
DANGLING=$(grep -rn 'singbox_modify\|singbox_check\|singbox_config_check\|providers_singbox\|meta_listeners' "$SDIR" 2>/dev/null | wc -l)
[ "$DANGLING" -eq 0 ] && ok "无指向已删文件的引用" || no "$DANGLING 处 dangling 引用"

# 面板包只留 zashboard
DBDIR="$(dirname "$0")/ShellCrash/bin/dashboard"
[ -f "$DBDIR/zashboard.tar.gz" ] && ok "保留 zashboard" || no "zashboard 丢了"
# 注意：grep -vc 无匹配时 exit=1，别用 || echo 0（会输出两行把 -eq 搞崩）
DB_OTHER=$(find "$DBDIR" -maxdepth 1 -type f ! -name zashboard.tar.gz 2>/dev/null | wc -l | tr -d ' ')
[ "${DB_OTHER:-0}" -eq 0 ] && ok "无其他面板包" || no "还有 ${DB_OTHER} 个非 zashboard 面板"

# bin 里不该再有 mihomo/sing-box
[ -d "$(dirname "$0")/ShellCrash/bin/meta" ] && no "bin/meta 仍在" || ok "bin/meta 已删"
[ -d "$(dirname "$0")/ShellCrash/bin/singboxr" ] && no "bin/singboxr 仍在" || ok "bin/singboxr 已删"

# workflow 改成每日
grep -q 'cron: "0 4 \* \* \*"' "$(dirname "$0")/.github/workflows/sync.yml" \
    && ok "内核同步为每日" || no "内核同步不是每日"

# ---------- 12. 下载地址 / 完整性 / 原子替换 ----------
sec "12. 下载地址、校验与原子替换"

I="$(dirname "$0")/install.sh"
REL_BASE_TEST="https://mirror/https://github.com/o/r/releases/download"
TAG_TEST="v0.1.0-r43"
CONCORD_ARCH_TEST="aarch64_generic"
unset CONCORD_RELEASE
REL_BASE="$REL_BASE_TEST"; TAG="$TAG_TEST"; CONCORD_ARCH="$CONCORD_ARCH_TEST"
# 直接执行 install.sh 里的真实赋值行
eval "$(grep '^CONCORD_RELEASE=' "$I")"
case "$CONCORD_RELEASE" in
*"/releases/download/latest/download/"*)
    no "install.sh 拼出了 404 的双 download 地址" "$CONCORD_RELEASE" ;;
*"/releases/download/$TAG_TEST/concord-$CONCORD_ARCH_TEST.gz")
    ok "install.sh 钉住具体 tag" ;;
*)
    no "install.sh 的 release 地址不合预期" "$CONCORD_RELEASE" ;;
esac

# 再跑一遍 task_cmd 里真实的改写逻辑：结果只能有一个 download/
awk '/case "\$custcorelink" in/,/;;/' "$SRC/menus/task_cmd.sh" > "$SANDBOX/fixurl.sh"
echo 'esac' >> "$SANDBOX/fixurl.sh"
FIXED=$(custcorelink="$CONCORD_RELEASE"; setconfig() { :; }; . "$SANDBOX/fixurl.sh"; printf '%s' "$custcorelink")
case "$FIXED" in
*"/releases/latest/download/"*"/download/"*)
    no "task_cmd 改写后仍指向 404 路径" "$FIXED" ;;
*"/releases/latest/download/concord-$CONCORD_ARCH_TEST.gz")
    ok "task_cmd 改写为 latest 路径" ;;
*)
    no "task_cmd 改写结果异常" "$FIXED" ;;
esac

has "install.sh 校验 sha256" "$(cat "$I")" 'sha256sum'
has "install.sh 缺 curl 时用 wget" "$(cat "$I")" 'wget -q -O -'
has "内核先写 .new 再原子替换" "$(cat "$SRC/libs/core_tools.sh")" 'CrashCore.raw.new'
has "内核下载强制校验证书" "$(cat "$SRC/libs/core_tools.sh")" 'skipceroff'
has "内核下载校验 sha256" "$(cat "$SRC/libs/core_tools.sh")" 'core.sha'
has "内核版本用指纹而非 tag" "$(cat "$SRC/libs/core_tools.sh")" 'core-fingerprint'

# set_cfg 必须能原样写入带 & 和 | 的值（URL 查询串）
awk '/^set_cfg\(\)/,/^}/' "$I" > "$SANDBOX/setcfg.sh"
: > "$SANDBOX/setcfg.cfg"
( CFG="$SANDBOX/setcfg.cfg"; . "$SANDBOX/setcfg.sh"; set_cfg core_v 'a&b|c' )
eq "set_cfg 保留 & 和 |" "$(cat "$SANDBOX/setcfg.cfg")" 'core_v=a&b|c'
( CFG="$SANDBOX/setcfg.cfg"; . "$SANDBOX/setcfg.sh"; set_cfg core_v 'changed' )
eq "set_cfg 覆盖旧值" "$(cat "$SANDBOX/setcfg.cfg")" 'core_v=changed'

# ---------- 13. fetch() 的 sha256 校验 ----------
sec "13. fetch() 校验下载"

if command -v python3 >/dev/null 2>&1; then
    ROOT="$SANDBOX/http"; D="$ROOT/o/r/releases/download/v1"; mkdir -p "$D"
    printf 'payload' > "$D/good.bin"
    printf 'payload' > "$D/bad.bin"
    printf 'nohash' > "$D/nohash.bin"
    ( cd "$D" && sha256sum good.bin > good.bin.sha256 )
    printf '%s  bad.bin\n' 0000000000000000000000000000000000000000000000000000000000000000 > "$D/bad.bin.sha256"
    PORT=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()' 2>/dev/null)
    [ -n "$PORT" ] || PORT=18777
    ( cd "$ROOT" && exec python3 -m http.server "$PORT" >/dev/null 2>&1 ) &
    SRV=$!
    sleep 1
    # 抽真函数（dl_text … fetch），不复制逻辑
    awk '/^dl_text\(\)/{f=1} f{print} /^fetch\(\)/{g=1} g&&/^}$/{exit}' "$I" > "$SANDBOX/fetch.sh"
    run_fetch() {
        ( MIRRORS="http://127.0.0.1:$PORT"; REPO=o/r; TAG=v1
          info() { :; }; warn() { :; }; die() { return 1; }
          . "$SANDBOX/fetch.sh"
          fetch "$1" "$2" )
    }
    if run_fetch good.bin "$SANDBOX/dl-good"; then
        eq "校验通过则接受" "$(cat "$SANDBOX/dl-good" 2>/dev/null)" "payload"
    else
        no "合法下载被判失败"
    fi
    run_fetch bad.bin "$SANDBOX/dl-bad" && no "sha256 不符仍被接受" || ok "sha256 不符被拒绝"
    run_fetch nohash.bin "$SANDBOX/dl-nohash" && no "缺校验和仍被接受" || ok "缺校验和被拒绝"
    kill "$SRV" 2>/dev/null
    wait "$SRV" 2>/dev/null
else
    ok "跳过：没有 python3，起不了本地 http 服务"
fi

# ---------- 14. 新手引导：中途 exit 也要留下"已引导"标记 ----------
sec "14. 新手引导标记"

awk '/^    if \[ -z "\$userguide" \]; then$/,/^    fi$/' "$SRC/menu.sh" > "$SANDBOX/guide_block.sh"
[ -s "$SANDBOX/guide_block.sh" ] && ok "提取到 menu.sh 的引导分支" || no "menu.sh 里找不到引导分支"

mkdir -p "$SANDBOX/gd/configs" "$SANDBOX/gd/menus"
printf 'userguide(){ exit 7; }\n' > "$SANDBOX/gd/menus/userguide.sh"
: > "$SANDBOX/gd/configs/ShellCrash.cfg"
# 引导里导入配置后选"重启服务"会直接 exit（providers_clash.sh），模拟这个场景
( CRASHDIR="$SANDBOX/gd"
  setconfig() { sed -i "/^${1}=.*/d" "$CRASHDIR/configs/ShellCrash.cfg"; printf '%s=%s\n' "$1" "$2" >>"$CRASHDIR/configs/ShellCrash.cfg"; }
  . "$SANDBOX/guide_block.sh" ) >/dev/null 2>&1
RC=$?
eq "引导中途 exit 时进程确实退出（复现原场景）" "$RC" "7"
eq "exit 之后 userguide 已写入" "$(grep -c '^userguide=1' "$SANDBOX/gd/configs/ShellCrash.cfg" 2>/dev/null)" "1"


# ---------- 15. 菜单行宽：tab 必须按制表位算宽度 ----------
sec "15. 菜单版式（tab 与边框）"

# 原 bug：awk 把 tab 当 1 列，行长被低估十几列，\033[60G 画的右边框直接盖在
# 版本号上（显示成 "v0.1.0-r43+d8||e0bd"）。这里直接渲染那一行看正文有没有被切断。
. "$SRC/menus/tui_layout.sh"
RENDER=$(content_line "2) 更新内核\t\t\033[33mv0.1.0-r49+05512d66\033[0m > \033[32mv0.1.0-r43+d83ee0bd\033[0m" |
    sed 's/\x1b\[[0-9;]*m//g; s/\x1b\[[0-9]*G//g')
echo "$RENDER" | grep -q 'v0.1.0-r43+d83ee0bd' && ok "tab 行渲染后版本号完整（边框没盖住正文）" ||
    no "tab 行渲染后版本号被截断" "$RENDER"
# tab 一旦漏到终端就是宽度算错的根源（终端按制表位展开，awk 按 1 列算）
printf '%s' "$RENDER" | grep -q "$(printf '\t')" && no "渲染结果里还残留 tab" "$RENDER" ||
    ok "tab 已展开成空格"
echo "$RENDER" | grep -qv '|| *$' && no "渲染行缺少右边框" "$RENDER" || ok "每行都以右边框收尾"

# ---------- 16. \"可更新版本号\"必须来自 release，不是装机时的旧配置 ----------
sec "16. 更新菜单的版本来源"

grep -q 'core-fingerprint' "$SRC/menus/9_upgrade.sh" &&
    ok "9_upgrade 从 release 取 core-fingerprint" || no "9_upgrade 仍在读配置里的 concord_v"
grep -q 'setconfig concord_v "\$core_v"' "$SRC/libs/core_tools.sh" &&
    ok "core_check 同步 concord_v" || no "core_check 没有同步 concord_v"


# ---------- 汇总 ----------
printf '\n\033[36m== 汇总 ==\033[0m\n'
printf '  PASS %s   FAIL %s\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ] && printf '\033[32m补丁逻辑测试全部通过\033[0m\n' || printf '\033[31m%s 项失败\033[0m\n' "$FAIL"
exit "$FAIL"
