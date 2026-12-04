

[ -n "$(find --help 2>&1 | grep -o size)" ] && find_para=' -size +2000'             #find命令兼容

#根据环境权衡决定是否把裸二进制存于$BINDIR(rom)——省RAM，前提是rom装得下
#$1=裸二进制字节数。仅当$TMPDIR在内存(tmpfs)时裸存才省RAM；
#再按$BINDIR文件系统估算裸二进制落盘体积(透明压缩fs约2:1)，需留有余量($raw_margin,默认8M)
store_raw_worth_it(){
    case "$(df -P -T "$TMPDIR" 2>/dev/null | awk 'END{print $2}')" in tmpfs|ramfs) ;; *) return 1 ;; esac
    rom_free=$(df -P -k "$BINDIR" 2>/dev/null | awk 'END{print $4}')          #KB
    [ -z "$rom_free" ] && return 1
    case "$(df -P -T "$BINDIR" 2>/dev/null | awk 'END{print $2}')" in
        squashfs|ubifs|overlay|overlayfs) est=$(( ${1:-0}/1024/2 )) ;;    #透明压缩，约2:1
        *) est=$(( ${1:-0}/1024 )) ;;                                     #无压缩，全量
    esac
    [ $(( rom_free - est )) -gt "${raw_margin:-8192}" ] && return 0 || return 1
}

# 内核校验：路由器没有 sha256sum 时用 openssl（小米原厂 busybox 不带 sha256sum）
core_sha256() { # $1=文件
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | cut -d' ' -f1
    elif command -v openssl >/dev/null 2>&1; then
        openssl dgst -sha256 "$1" 2>/dev/null | sed 's/.*= *//'
    else
        return 1
    fi
}

core_unzip() { #$1:需要解压的文件 $2:目标文件名
    if echo "$1" |grep -q 'tar.gz$' ;then
        [ "$BINDIR" = "$TMPDIR" ] && rm -rf "$TMPDIR"/CrashCore #小闪存模式防止空间不足
        [ -n "$(tar --help 2>&1 | grep -o 'no-same-owner')" ] && tar_para='--no-same-owner' #tar命令兼容
        mkdir -p "$TMPDIR"/core_tmp
        tar -zxf "$1" ${tar_para} -C "$TMPDIR"/core_tmp/
        for file in $(find "$TMPDIR"/core_tmp $find_para 2>/dev/null); do
            [ -f "$file" ] && [ -n "$(echo $file | sed 's#.*/##' | grep -iE '(CrashCore|sing|meta|mihomo|clash|pre)')" ] && mv -f "$file" "$TMPDIR"/"$2"
        done
        rm -rf "$TMPDIR"/core_tmp
    elif echo "$1" |grep -q '.gz$' ;then
        gunzip -c "$1" > "$TMPDIR"/"$2"
    elif echo "$1" |grep -q '.raw$' ;then
        ln -sf "$1" "$TMPDIR"/"$2"
    elif echo "$1" |grep -q '.upx$' ;then
        ln -sf "$1" "$TMPDIR"/"$2"
    else
        mv -f "$1" "$TMPDIR"/"$2"
    fi
    chmod +x "$TMPDIR"/"$2"
}
core_find(){
    if [ ! -f "$TMPDIR"/CrashCore ];then
        [ -n "$(find "$CRASHDIR"/CrashCore.* $find_para 2>/dev/null)" ] && [ "$CRASHDIR" != "$BINDIR" ] &&
            mv -f "$CRASHDIR"/CrashCore.* "$BINDIR"/
        # 优先用 CrashCore.raw（当前内核），排除备份文件，避免 find 顺序不确定选到 .bak
        core_dir=$(find "$BINDIR"/CrashCore.raw $find_para 2>/dev/null | head -n 1)
        [ -z "$core_dir" ] && core_dir=$(find "$BINDIR"/CrashCore.* $find_para 2>/dev/null | grep -v '\.bak' | head -n 1)
        [ -n "$core_dir" ] && core_unzip "$core_dir" CrashCore
    fi
}
core_check(){
    [ -n "$(pidof CrashCore)" ] && "$CRASHDIR"/start.sh stop #停止内核服务防止内存不足
    core_unzip "$1" core_new
    v=''
    # 按二进制的实际能力判定内核类型，不依赖配置里的 $crashcore——
    # 配置可能与实际内核不符（例如首次安装的兜底值是 meta，而下载的却是 concord）。
    if "$TMPDIR"/core_new run -h 2>&1 | grep -qi 'concord'; then
        # Concord (Rust)：没有 -v，也没有 -t 的帮助输出，二进制自己报不出装的是哪一版。
        # 版本只能由调用方告知：update_core 从 core-version 取到 crash_v_new，
        # 菜单更新则直接读 release。优先用本轮确定的 crash_v_new，其次才是配置里
        # 的 concord_v —— 后者是上一次安装留下的，拿它回写会把 core_v 写回旧版本，
        # 于是"已是最新"永远成立、自动更新再也不触发。
        # 数据目录必须独立，否则 concord 会往 $BINDIR 里写自己的 config.yaml。
        v="${crash_v_new:-${concord_v:-0.1.0}}"
        COMMAND='"$TMPDIR/CrashCore run -c $TMPDIR/config.yaml -d $TMPDIR/concord-home"'
    elif "$TMPDIR"/core_new -h 2>&1 | grep -q '\-t';then
        v=$("$TMPDIR"/core_new -v 2>/dev/null | head -n 1 | sed 's/ linux.*//;s/.* //')
        COMMAND='"$TMPDIR/CrashCore -d $BINDIR -f $TMPDIR/config.yaml"'
    fi
    if [ -z "$v" ]; then
        rm -rf "$1" "$TMPDIR"/core_new
        return 2
    else
        # 先写 .new 再 rename：原来是先 rm 掉旧内核再 mv，midway 失败就没有内核了
        case "$zip_type" in
        upx)  _keep=CrashCore.upx ;;
        '')   _keep='' ;;
        *)    _keep="CrashCore.$zip_type" ;;
        esac
        if [ "$zip_type" = 'upx' ];then
            mv -f "$1" "$BINDIR/$_keep.new" && mv -f "$BINDIR/$_keep.new" "$BINDIR/$_keep" || return 2
            rm -f "$TMPDIR"/core_new
            ln -sf "$BINDIR/$_keep" "$TMPDIR/CrashCore"
        elif store_raw_worth_it "$(wc -c < "$TMPDIR/core_new")" ;then
            mv -f "$TMPDIR/core_new" "$BINDIR/CrashCore.raw.new" && mv -f "$BINDIR/CrashCore.raw.new" "$BINDIR/CrashCore.raw" || return 2
            _keep=CrashCore.raw
            rm -f "$1"
            ln -sf "$BINDIR/CrashCore.raw" "$TMPDIR/CrashCore"
        elif [ -z "$zip_type" ];then
            gzip -c "$TMPDIR/core_new" > "$BINDIR/CrashCore.gz.new" && mv -f "$BINDIR/CrashCore.gz.new" "$BINDIR/CrashCore.gz" || return 2
            _keep=CrashCore.gz
            mv -f "$TMPDIR/core_new" "$TMPDIR/CrashCore"
        else
            mv -f "$1" "$BINDIR/$_keep.new" && mv -f "$BINDIR/$_keep.new" "$BINDIR/$_keep" || return 2
            mv -f "$TMPDIR/core_new" "$TMPDIR/CrashCore"
        fi
        # 落盘成功后再清掉别的形态，避免两三个内核副本同时占空间
        for _f in CrashCore.tar.gz CrashCore.gz CrashCore.upx CrashCore.raw; do
            [ "$_f" = "$_keep" ] || rm -f "$BINDIR/$_f"
        done
        core_v="$v"
        setconfig COMMAND "$COMMAND" "$CRASHDIR"/configs/command.env && . "$CRASHDIR"/configs/command.env
        setconfig crashcore "$crashcore"
        setconfig core_v "$core_v"
        # concord_v 是 install.sh 写的旧变量，9_upgrade 用它显示"可更新版本"。
        # 内核一升级就落后于 core_v，两边同步掉，避免再次出现"已装 r49 却显示
        # 可升级到 r43"。
        setconfig concord_v "$core_v"
        setconfig custcorelink "$custcorelink"
        return 0
    fi
}
core_webget(){
    . "$CRASHDIR"/libs/web_get_bin.sh
    . "$CRASHDIR"/libs/check_target.sh
    # concord 的二进制报不出自己的版本（run -h 只说 session token missing），
    # core_check 只能靠变量回写 core_v。这个变量必须在下载前定好，否则会拿
    # 上一次安装残留的 concord_v 当版本号——菜单更新和定时任务两条路径都走这里，
    # 所以统一在这一层取，不要指望调用方各自记得设。
    # 取指纹而不是 tag：同一个 tag 下 CI 会重发资产，只比 tag 会判定"已是最新"。
    if [ -z "${crash_v_new:-}" ] && echo "$crashcore" | grep -qi 'concord'; then
        webget "$TMPDIR/concord_corever" "$rel/core-fingerprint" echooff '' skipceroff
        crash_v_new=$(head -1 "$TMPDIR/concord_corever" 2>/dev/null)
        if [ -z "$crash_v_new" ]; then # 老 release 没有指纹资产，退回 tag
            webget "$TMPDIR/concord_corever" "$rel/core-version" echooff '' skipceroff
            crash_v_new=$(head -1 "$TMPDIR/concord_corever" 2>/dev/null)
        fi
        rm -f "$TMPDIR/concord_corever"
    fi
    _rc=0
    if [ -z "$custcorelink" ];then
        [ -z "$zip_type" ] && zip_type='tar.gz'
        #若环境适合裸存(见store_raw_worth_it，按典型核心~45M估算)，避免下载upx，改取tar.gz的裸二进制
        [ "$zip_type" = 'upx' ] && store_raw_worth_it 47185920 && zip_type='tar.gz'
        get_bin "$TMPDIR/Coretmp.$zip_type" "bin/$crashcore/${target}-linux-${cpucore}.$zip_type" || _rc=1
    else
        case "$custcorelink" in
            *.tar.gz) zip_type="tar.gz" ;;
            *.gz)     zip_type="gz" ;;
            *.upx)    zip_type="upx" ;;
        esac
        # 第五个参数 skipceroff = 不跳过证书校验（webget 默认是 -k，root 跑的东西不能这样）
        if [ -n "$zip_type" ]; then
            webget "$TMPDIR/Coretmp.$zip_type" "$custcorelink" '' '' skipceroff || _rc=1
        else
            _rc=1
        fi
    fi
    if [ "$_rc" != 0 ]; then
        rm -f "$TMPDIR/Coretmp.$zip_type"
        return 1
    fi
    # 资产校验：release 里每个 .gz 都配了 .sha256。拿不到校验和（自定义链接）时放行，
    # 拿得到就必须对得上——下载来的二进制是要以 root 执行的。
    case "$custcorelink" in
    *concord*)
        if _got=$(core_sha256 "$TMPDIR/Coretmp.$zip_type"); then
            if webget "$TMPDIR/core.sha" "$custcorelink.sha256" echooff '' skipceroff; then
                _want=$(cut -d' ' -f1 "$TMPDIR/core.sha" 2>/dev/null | head -1)
                rm -f "$TMPDIR/core.sha"
                [ "$_want" = "$_got" ] || {
                    command -v logger >/dev/null 2>&1 && logger "内核 sha256 不符（期望 $_want 实际 $_got），拒绝安装" 31
                    rm -f "$TMPDIR/Coretmp.$zip_type"
                    return 1
                }
            else
                command -v logger >/dev/null 2>&1 && logger "取不到内核 sha256，跳过校验（$custcorelink）" 33
            fi
        else
            command -v logger >/dev/null 2>&1 && logger "没有 sha256sum/openssl，跳过内核校验" 33
        fi
        ;;
    esac
    #校验内核
    core_check "$TMPDIR/Coretmp.$zip_type"
}
