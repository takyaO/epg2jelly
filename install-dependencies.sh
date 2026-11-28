#!/usr/bin/env bash
set -Eeuo pipefail

trap 'status=$?; printf "\nセットアップに失敗しました (line %s, exit %s)。直前のエラーを確認してください。\n" "$LINENO" "$status" >&2; exit "$status"' ERR

readonly FFMPEG_VERSION="${FFMPEG_VERSION:-6.1.1}"
readonly BUILD_DIR="$(mktemp -d "${TMPDIR:-/tmp}/epg2jelly-install.XXXXXX")"
readonly SOURCE_NOTICE="ソース取得先が利用できません。リポジトリの移転・アーカイブ状況を確認し、新しい取得先を探してから再実行してください。"

cleanup() {
    rm -rf -- "$BUILD_DIR"
}
trap cleanup EXIT

ask_yes_no() {
    local prompt="$1" default="$2" answer suffix
    if [[ "$default" == "yes" ]]; then suffix='[Y/n]'; else suffix='[y/N]'; fi
    while true; do
        read -r -p "$prompt $suffix " answer
        answer="${answer:-$default}"
        case "$answer" in
            y|Y|yes|YES) return 0 ;;
            n|N|no|NO) return 1 ;;
            *) printf 'y または n を入力してください。\n' ;;
        esac
    done
}

require_interactive() {
    if [[ ! -t 0 ]]; then
        printf 'このインストーラーは機能・ライセンス確認のため対話端末で実行してください。\n' >&2
        exit 2
    fi
}

clone_source() {
    local destination="$1"
    shift
    if ! git clone "$@" "$destination"; then
        printf '\n警告: %s\n取得元: %s\n' "$SOURCE_NOTICE" "$*" >&2
        return 1
    fi
}

install_packages() {
    "${SUDO[@]}" apt-get install -y --no-install-recommends "$@"
}

# APTに導入可能な候補バージョンがあるか確認する。
apt_has_candidate() {
    local candidate
    candidate="$(LC_ALL=C apt-cache policy "$1" 2>/dev/null | awk '/Candidate:/ { print $2; exit }' || true)"
    [[ -n "$candidate" && "$candidate" != '(none)' ]]
}

# QSVで実際にエンコードできるか短い合成映像で確認する(GPU世代・ドライバー構成による差を検出するため)。
# 実運用(enc.js)と同じく -init_hw_device で明示的にQSVデバイスを作成する。
# (暗黙のセッション作成だけでは、libvaが古い環境の失敗を検出できない)
qsv_smoke_test() {
    local encoder error_output
    for encoder in h264_qsv hevc_qsv; do
        if ! error_output="$(timeout 60 /usr/local/bin/ffmpeg -hide_banner -loglevel error -nostdin \
            -init_hw_device qsv=qsv:hw \
            -f lavfi -i testsrc2=size=1280x720:rate=30:duration=1 \
            -pix_fmt nv12 -c:v "$encoder" -f null - 2>&1 >/dev/null)"; then
            printf '  %s: 失敗\n' "$encoder" >&2
            printf '%s\n' "$error_output" | tail -n 5 | sed 's/^/      /' >&2
            return 1
        fi
        printf '  %s: OK\n' "$encoder"
    done
}

have_command() {
    command -v "$1" >/dev/null 2>&1
}

# nodejsのAPT候補がnpmを内包しているか(NodeSource版などは npm パッケージと競合する)。
nodejs_bundles_npm() {
    local candidate
    candidate="$(LC_ALL=C apt-cache policy nodejs 2>/dev/null | awk '/Candidate:/ { print $2; exit }' || true)"
    if [[ -z "$candidate" || "$candidate" == '(none)' ]]; then
        return 1
    fi
    LC_ALL=C apt-cache show "nodejs=$candidate" 2>/dev/null | grep -Eq '^Conflicts:.*[ ,]npm([ ,(]|$)'
}

# システムのlibvaのマイナーバージョン番号(VA-API 1.N の N)を返す。取得できなければ空。
# pkg-configはVA-APIのバージョン(1.N.x)、APTのパッケージ版は 2.N.x を返す。体系が異なるため、どちらもNだけを取り出す。
detect_libva_minor() {
    local version
    version="$(pkg-config --modversion libva 2>/dev/null || true)"
    if [[ -z "$version" ]]; then
        version="$(LC_ALL=C apt-cache policy libva-dev 2>/dev/null | awk '/Candidate:/ { print $2; exit }' || true)"
    fi
    if [[ "$version" =~ ^([0-9]+:)?[0-9]+\.([0-9]+) ]]; then
        printf '%s\n' "${BASH_REMATCH[2]}"
    fi
    return 0
}

# FFmpegのQSVバックエンドを決める。libvpl(oneVPL)版の明示的なQSVデバイス作成(-init_hw_device qsv)は、
# libva 2.15以上とVA-API 1.15以上対応のドライバーが必要。それ未満(Ubuntu 22.04のapt構成など)ではlibmfx(Media SDK)版を使う。
choose_qsv_backend() {
    local minor
    minor="$(detect_libva_minor)"
    if [[ -n "$minor" ]] && (( minor < 15 )); then
        printf 'libmfx\n'
    else
        printf 'libvpl\n'
    fi
}

# Intel Media SDKのランタイム(libmfx1)を導入する。Tiger Lake未満のIntel GPUで、libvpl経由のQSVを使うために必要。
# 新しいUbuntu(26.04など)のAPTには無いため、その場合はUbuntu 24.04(noble)のアーカイブから署名検証つきで取得する。
install_media_sdk_runtime() {
    local keyring=/usr/share/keyrings/ubuntu-archive-keyring.gpg work log deb
    local manual_url=http://archive.ubuntu.com/ubuntu/pool/universe/i/intel-mediasdk/libmfx1_22.5.4-1_amd64.deb
    if apt_has_candidate libmfx1; then
        install_packages libmfx1
        return
    fi
    if [[ ! -r "$keyring" ]]; then
        printf '警告: libmfx1がAPTに無く、Ubuntu以外のため自動取得できません。\n' >&2
        return 1
    fi
    work="$BUILD_DIR/noble-apt"
    mkdir -p "$work/lists/partial" "$work/cache/archives/partial"
    printf 'deb [arch=amd64 signed-by=%s] http://archive.ubuntu.com/ubuntu noble universe\n' "$keyring" > "$work/noble.list"
    local apt_opts=(-o "Dir::Etc::sourcelist=$work/noble.list" -o 'Dir::Etc::sourceparts=-'
        -o "Dir::State::lists=$work/lists" -o "Dir::Cache=$work/cache")
    if ! log="$(apt-get "${apt_opts[@]}" update 2>&1)"; then
        printf '%s\n' "$log" | tail -n 5 >&2
        printf '警告: Ubuntu 24.04のパッケージ情報を取得できませんでした。手動で導入する場合: curl -fLO %s && sudo apt install ./%s\n' "$manual_url" "${manual_url##*/}" >&2
        return 1
    fi
    if ! log="$(cd "$work" && apt-get "${apt_opts[@]}" download libmfx1 2>&1)"; then
        printf '%s\n' "$log" | tail -n 5 >&2
        printf '警告: libmfx1を取得できませんでした。手動で導入する場合: curl -fLO %s && sudo apt install ./%s\n' "$manual_url" "${manual_url##*/}" >&2
        return 1
    fi
    deb="$(compgen -G "$work/libmfx1_*_amd64.deb" | head -n 1 || true)"
    if [[ -z "$deb" ]]; then
        printf '警告: 取得したlibmfx1のパッケージファイルが見つかりません。\n' >&2
        return 1
    fi
    "${SUDO[@]}" apt-get install -y --no-install-recommends "$deb"
}

# VAAPIで実際にエンコードできるか、アクセス可能な全レンダーノードで短い合成映像を試す。
# 1つ以上のノードで全エンコーダーが成功すれば成功(複数GPU環境では使えるノードも表示する)。
vaapi_smoke_test() {
    local node encoder failed error_output ok_nodes=()
    for node in /dev/dri/renderD*; do
        [[ -e "$node" && -r "$node" && -w "$node" ]] || continue
        failed=no
        printf '  %s\n' "$node"
        for encoder in "$@"; do
            if error_output="$(timeout 60 /usr/local/bin/ffmpeg -hide_banner -loglevel error -nostdin \
                -vaapi_device "$node" \
                -f lavfi -i testsrc2=size=1280x720:rate=30:duration=1 \
                -vf 'format=nv12,hwupload' -c:v "$encoder" -f null - 2>&1 >/dev/null)"; then
                printf '    %s: OK\n' "$encoder"
            else
                printf '    %s: 失敗\n' "$encoder"
                printf '%s\n' "$error_output" | tail -n 5 | sed 's/^/        /'
                failed=yes
            fi
        done
        if [[ "$failed" == no ]]; then
            ok_nodes+=("$node")
        fi
    done
    if (( ${#ok_nodes[@]} > 0 )); then
        printf '  動作確認できたデバイス: %s\n' "${ok_nodes[*]}"
        return 0
    fi
    return 1
}

# VAAPI/QSVはレンダーノード(/dev/dri/renderD*)を読み書きできる必要がある。
render_node_accessible() {
    local node
    for node in /dev/dri/renderD*; do
        if [[ -e "$node" && -r "$node" && -w "$node" ]]; then
            return 0
        fi
    done
    return 1
}

detect_gpu() {
    # 複数GPU環境(iGPU+dGPUなど)でも探索順に依存しないよう、全カードを確認して
    # Intel > AMD > NVIDIA の優先順位で1つ選ぶ。
    local vendor_file has_intel=no has_amd=no has_nvidia=no
    for vendor_file in /sys/class/drm/card[0-9]*/device/vendor; do
        [[ -r "$vendor_file" ]] || continue
        case "$(cat "$vendor_file" 2>/dev/null || true)" in
            0x8086) has_intel=yes ;;
            0x1002) has_amd=yes ;;
            0x10de) has_nvidia=yes ;;
        esac
    done
    if [[ "$has_intel" == yes ]]; then
        printf 'intel\n'
    elif [[ "$has_amd" == yes ]]; then
        printf 'amd\n'
    elif [[ "$has_nvidia" == yes ]]; then
        printf 'nvidia\n'
    else
        printf 'unknown\n'
    fi
}

require_interactive
if [[ ! -r /etc/os-release ]] || ! grep -Eq '^(ID|ID_LIKE)=.*(debian|ubuntu)' /etc/os-release; then
    printf 'このインストーラーはDebian/Ubuntu系のAPT環境専用です。\n' >&2
    exit 2
fi
if ! command -v apt-get >/dev/null; then
    printf 'apt-get が必要です。\n' >&2
    exit 2
fi
if [[ "$EUID" -eq 0 ]]; then
    SUDO=()
else
    command -v sudo >/dev/null || { printf 'sudo が必要です。\n' >&2; exit 2; }
    SUDO=(sudo)
fi

gpu="$(detect_gpu)"
# 検出結果に合わせて有効な選択肢だけを提示し、推奨を1番にする(Enterで推奨を選択)。
printf '検出GPU: %s\n' "$gpu"
case "$gpu" in
    intel)
        # QSVはVAAPIを含む上位の選択肢。QSV用パッケージがAPTで見つかる場合はQSVを推奨する。
        if [[ "$(choose_qsv_backend)" == libmfx ]]; then
            qsv_menu_packages=(libmfx-dev libmfx1)
            qsv_menu_gpu='Broadwell以降のIntel GPU向け'
        else
            qsv_menu_packages=(libvpl-dev libvpl2)
            qsv_menu_gpu='Tiger Lake以降のIntel GPU向け。それ以前はVAAPIのみを選択'
        fi
        qsv_menu_ready=yes
        for qsv_menu_package in "${qsv_menu_packages[@]}"; do
            if ! apt_has_candidate "$qsv_menu_package"; then
                qsv_menu_ready=no
            fi
        done
        if [[ "$qsv_menu_ready" == yes ]]; then
            hw_modes=(intel vaapi cpu)
            hw_labels=("Intel QSV + VAAPI (推奨。$qsv_menu_gpu)" 'VAAPIのみ (旧世代向けのi965ドライバーも選択可)' 'CPUのみ (libx264)')
        else
            hw_modes=(vaapi intel cpu)
            hw_labels=('VAAPI (推奨)' 'Intel QSV + VAAPI (現在のAPT情報ではQSV用パッケージが見つかりません。導入に失敗する可能性があります)' 'CPUのみ (libx264)')
        fi
        ;;
    amd)
        hw_modes=(vaapi cpu)
        hw_labels=('VAAPI (推奨。Mesaドライバーを導入)' 'CPUのみ (libx264)')
        ;;
    *)
        hw_modes=(cpu vaapi)
        hw_labels=('CPUのみ (libx264) (推奨)' 'VAAPI (対応ドライバーを別途用意する必要があります)')
        printf '注意: %s GPUはVAAPIドライバーを自動導入できないため、CPUエンコードを推奨します。\n' "$gpu"
        ;;
esac
printf 'ハードウェアエンコードの選択:\n'
for i in "${!hw_modes[@]}"; do
    printf '  %d) %s\n' "$((i + 1))" "${hw_labels[$i]}"
done
read -r -p "選択 [1-${#hw_modes[@]}, default 1]: " hw_choice
hw_choice="${hw_choice:-1}"
if [[ ! "$hw_choice" =~ ^[0-9]+$ ]] || (( 10#$hw_choice < 1 || 10#$hw_choice > ${#hw_modes[@]} )); then
    printf '不正な選択です。\n' >&2
    exit 2
fi
hw_mode="${hw_modes[$((10#$hw_choice - 1))]}"
if [[ "$hw_mode" == intel && "$gpu" != intel ]]; then
    printf 'Intel QSVにはIntel GPUが必要ですが、検出結果は %s です。CPUまたはVAAPIを選択してください。\n' "$gpu" >&2
    exit 2
fi

intel_driver_package=intel-media-va-driver
if [[ "$gpu" == intel && "$hw_mode" == vaapi ]]; then
    printf 'Intel VAAPIドライバーはGPU世代に合わせて選択してください:\n  1) iHD (Broadwell以降向け、推奨)\n  2) i965 (Ivy Bridge / Haswellなど旧世代向け)\n'
    read -r -p '選択 [1-2, default 1]: ' intel_driver_choice
    case "${intel_driver_choice:-1}" in
        1) intel_driver_package=intel-media-va-driver ;;
        2)
            intel_driver_package=i965-va-driver
            printf '注意: i965世代のGPUはH.264のハードウェアエンコードのみ利用でき、HEVC(hevc_vaapi)のハードウェアエンコードには対応しません。\n'
            ;;
        *) printf '不正なIntel VAAPIドライバー選択です。\n' >&2; exit 2 ;;
    esac
fi
if [[ "$gpu" == intel && ( "$hw_mode" == vaapi || "$hw_mode" == intel ) &&
    "$intel_driver_package" == intel-media-va-driver ]]; then
    if ask_yes_no 'Intel non-free iHD media driverを使いますか? (free版ではGPUによってHEVCなど一部のエンコードが使えません。ライセンス条件を確認してください)' yes; then
        intel_driver_package=intel-media-va-driver-non-free
    fi
fi
with_wine=no
if ask_yes_no 'Wine 32-bit と winetricks も導入しますか? (APT削除検査を行い、削除があれば導入を中止します)' yes; then
    with_wine=yes
fi
with_fonts=no
if [[ "$with_wine" == yes ]] && ask_yes_no 'Wine向け allfonts を導入しますか? (各フォントのライセンス条件を確認してください)' yes; then
    with_fonts=yes
fi

packages=(
    build-essential cmake ninja-build checkinstall pkg-config git curl jq bc nasm yasm kakasi
    python3
    autoconf automake libtool meson
    libmp3lame-dev libopus-dev libvorbis-dev libvpx-dev libx264-dev libx265-dev
    libavcodec-dev libavformat-dev libavutil-dev libswscale-dev
    libdav1d-dev libaom-dev libass-dev libfreetype6-dev libgnutls28-dev
    libaribb24-dev libatomic-ops-dev libdevil-dev libsoundtouch-dev libxml2-dev
    libfontconfig1-dev fontconfig libdrm-dev libfdk-aac-dev
)
qsv_backend=none
case "$hw_mode" in
    vaapi)
        packages+=(libva-dev v4l-utils vainfo)
        if [[ "$gpu" == intel ]]; then
            packages+=("$intel_driver_package")
        elif [[ "$gpu" == amd ]]; then
            packages+=(mesa-va-drivers)
        else
            printf '警告: %s GPU向けのVAAPIドライバーは自動選択できません。\n' "$gpu" >&2
            printf 'GPUベンダー提供のVAAPIエンコード対応ドライバーを別途導入してください。利用できない場合はCPUエンコードを選択してください。\n' >&2
        fi
        ;;
    intel)
        # FFmpegのQSVバックエンドを決める。libvpl(oneVPL)版の明示的なQSVデバイス作成(-init_hw_device qsv)は、
        # libva 2.15以上とVA-API 1.15以上対応のドライバーが必要。Ubuntu 22.04のapt構成のようにそれ未満の環境では、
        # Intel Media SDK(libmfx)版を使う。
        qsv_backend="$(choose_qsv_backend)"
        if [[ "$qsv_backend" == libmfx ]]; then
            printf '注意: システムのlibva (VA-API 1.%s) は1.15未満のため、libvpl(oneVPL)版では -init_hw_device qsv が動作しません。\n' "$(detect_libva_minor)"
            printf 'Intel Media SDK (libmfx) 版のQSVを使用します。Media SDKは新しい世代のIntel GPU(Arcなど)に対応しない場合があります。\n'
            printf 'そのようなGPUでは、libvaとドライバーが新しいディストリビューション(Ubuntu 24.04以降など)を使用してください。\n'
        fi
        if [[ "$qsv_backend" == libvpl ]]; then
            packages+=(libva-dev libvpl-dev libvpl2 libmfx-gen1.2 "$intel_driver_package" v4l-utils vainfo)
        else
            packages+=(libva-dev libmfx-dev libmfx1 "$intel_driver_package" v4l-utils vainfo)
        fi
        ;;
esac
printf '\nAPT依存パッケージを更新・導入します。\n'
"${SUDO[@]}" apt-get update
if [[ "$intel_driver_package" == intel-media-va-driver-non-free ]] &&
    ! apt_has_candidate intel-media-va-driver-non-free; then
    printf '警告: intel-media-va-driver-non-free がAPTで見つかりません (Debianはnon-free、Ubuntuはmultiverseの有効化が必要です)。\n' >&2
    printf 'free版の intel-media-va-driver に切り替えて続行します。\n' >&2
    for i in "${!packages[@]}"; do
        if [[ "${packages[$i]}" == intel-media-va-driver-non-free ]]; then
            packages[i]=intel-media-va-driver
        fi
    done
    intel_driver_package=intel-media-va-driver
fi
if [[ "$hw_mode" == intel && "$qsv_backend" == libmfx ]]; then
    for qsv_package in libmfx-dev libmfx1; do
        if ! apt_has_candidate "$qsv_package"; then
            printf '警告: Intel QSVに必要なAPTパッケージ %s が見つかりません。\n' "$qsv_package" >&2
            printf 'QSVビルドは続行できません。使用ディストリビューションの対応パッケージを確認するか、VAAPI/CPUを選択してください。\n' >&2
            exit 2
        fi
    done
elif [[ "$hw_mode" == intel ]]; then
    for qsv_package in libvpl-dev libvpl2; do
        if ! apt_has_candidate "$qsv_package"; then
            printf '警告: Intel QSVに必要なAPTパッケージ %s が見つかりません。\n' "$qsv_package" >&2
            printf 'QSVビルドは続行できません。使用ディストリビューションの対応パッケージを確認するか、VAAPI/CPUを選択してください。\n' >&2
            exit 2
        fi
    done
    if ! apt_has_candidate libmfx-gen1.2; then
        printf '警告: libmfx-gen1.2 (Intel GPUランタイム, Gen12以降向け) がAPTで見つかりません。導入せずに続行します。\n' >&2
        printf 'Gen12以降のGPUでQSVを使う場合は、対応ランタイムを別途導入してください。\n' >&2
        qsv_packages=()
        for i in "${!packages[@]}"; do
            if [[ "${packages[$i]}" != libmfx-gen1.2 ]]; then
                qsv_packages+=("${packages[$i]}")
            fi
        done
        packages=("${qsv_packages[@]}")
    fi
fi
# nodejs/npm: 導入済みならそのまま使う。未導入なら、npmを内包するnodejs(NodeSource版など)かどうかで導入するパッケージを変える。
# (npmを内包するnodejsにUbuntu/Debianのnpmパッケージを併せて指定すると、依存関係が競合して導入に失敗する)
if ! have_command node; then
    packages+=(nodejs)
    if ! have_command npm && ! nodejs_bundles_npm; then
        packages+=(npm)
    fi
elif ! have_command npm; then
    packages+=(npm)
fi
install_packages "${packages[@]}"
if [[ "$hw_mode" == intel && "$qsv_backend" == libvpl ]]; then
    # libvpl-dev が提供するpkg-config名は vpl (libvpl ではない)。2.6はoneVPLのAPIバージョン。
    vpl_version="$(pkg-config --modversion vpl 2>/dev/null || true)"
    if [[ -z "$vpl_version" ]] || ! dpkg --compare-versions "$vpl_version" ge 2.6; then
        printf '警告: Intel QSVにはoneVPL API 2.6以上(libvpl-dev)が必要ですが、検出結果は %s です。\n' "${vpl_version:-取得不可}" >&2
        printf 'QSVビルドは続行できません。使用ディストリビューションの対応パッケージを確認するか、VAAPI/CPUを選択してください。\n' >&2
        exit 2
    fi
fi

if [[ "$with_wine" == yes ]]; then
    printf '\nWine 32-bit の安全確認を行います。\n'
    if ! dpkg --print-foreign-architectures | grep -qx i386; then
        "${SUDO[@]}" dpkg --add-architecture i386
    fi
    if ! "${SUDO[@]}" apt-get update; then
        printf '警告: i386用APT更新に失敗したためWineの導入を中止します。\n' >&2
    else
        wine_plan="$BUILD_DIR/wine-apt-plan.txt"
        if ! "${SUDO[@]}" apt-get -s --no-remove install wine32:i386 winetricks >"$wine_plan" 2>&1; then
            printf '警告: WineのAPTシミュレーションに失敗しました。Wineは導入しません。\n' >&2
            sed -n '1,100p' "$wine_plan" >&2
        elif grep -Eq '^(Remv|Remove):? ' "$wine_plan"; then
            printf '警告: Wine導入計画に既存パッケージの削除が含まれるため、システム保護のため導入を中止します。\n' >&2
            grep -E '^(Remv|Remove):? ' "$wine_plan" >&2
        elif ! "${SUDO[@]}" apt-get -y --no-remove install wine32:i386 winetricks; then
            printf '警告: Wineを --no-remove で導入できませんでした。APTによるパッケージ削除は許可していません。\n' >&2
        elif [[ "$with_fonts" == yes ]]; then
            # winetricksのVLGothic取得元(OSDN)は終了しており、Wayback Machineへのフォールバックでは
            # HTMLが保存されsha256不一致になる。有効なアーカイブを先にキャッシュへ配置する。
            vlgothic_url="${VLGOTHIC_URL:-https://mirrors.edge.kernel.org/yocto-sources/VLGothic-20141206.tar.xz}"
            vlgothic_dir="${W_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/winetricks}/vlgothic"
            vlgothic_file="$vlgothic_dir/VLGothic-20141206.tar.xz"
            if ! tar -tJf "$vlgothic_file" >/dev/null 2>&1; then
                vlgothic_tmp="$BUILD_DIR/VLGothic-20141206.tar.xz"
                if curl --fail --location --retry 3 --output "$vlgothic_tmp" "$vlgothic_url" &&
                    tar -tJf "$vlgothic_tmp" >/dev/null 2>&1; then
                    mkdir -p "$vlgothic_dir"
                    install -m 0644 "$vlgothic_tmp" "$vlgothic_file"
                else
                    printf '警告: VLGothicを %s から取得できませんでした。winetricks標準の取得元で続行します(失敗する場合があります)。\n' "$vlgothic_url" >&2
                fi
            fi
            printf 'winetricks allfonts を実行します。追加表示される個別ライセンス確認にも従ってください。\n'
            winetricks allfonts
        fi
    fi
fi

printf '\nソースビルドを開始します (一時作業場所: %s)\n' "$BUILD_DIR"

# AviSynth+ はCM解析ツールとFFmpegの入力に必要。
avisynth="$BUILD_DIR/AviSynthPlus"
clone_source "$avisynth" https://github.com/AviSynth/AviSynthPlus.git
if [[ "$(git -C "$avisynth" rev-parse --is-shallow-repository)" == true ]]; then
    if ! git -C "$avisynth" fetch --unshallow --tags origin; then
        printf '\n警告: AviSynth+のタグ・履歴を取得できませんでした。%s\n' "$SOURCE_NOTICE" >&2
        exit 1
    fi
elif ! git -C "$avisynth" fetch --tags origin; then
    printf '\n警告: AviSynth+のタグを取得できませんでした。%s\n' "$SOURCE_NOTICE" >&2
    exit 1
fi
if ! git -C "$avisynth" describe --tags --abbrev=0 >/dev/null 2>&1; then
    printf 'AviSynth+のHEADから到達できるGitタグがありません。タグ付きリリースを取得できるか確認してください。\n' >&2
    exit 1
fi
cmake -S "$avisynth" -B "$BUILD_DIR/avisynth-build" -G Ninja \
    -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX=/usr/local
avisynth_pc="$BUILD_DIR/avisynth-build/avs_core/avisynth.pc"
if [[ ! -f "$avisynth_pc" ]]; then
    printf 'AviSynth+のバージョン情報ファイルが見つかりません: %s\n' "$avisynth_pc" >&2
    exit 1
fi
avisynth_version="$(awk '$1 == "Version:" { print $2; exit }' "$avisynth_pc")"
if [[ -z "$avisynth_version" ]]; then
    printf 'AviSynth+のバージョンを %s から読み取れません。\n' "$avisynth_pc" >&2
    exit 1
fi
avisynth_pkgversion="${avisynth_version}-$(date --rfc-3339=date | tr -d '-')-git"
(
    cd "$BUILD_DIR/avisynth-build"
    "${SUDO[@]}" checkinstall \
        --pkgname=avisynth \
        --pkgversion="$avisynth_pkgversion" \
        --backup=no \
        --deldoc=yes \
        --delspec=yes \
        --deldesc=yes \
        --strip=yes \
        --stripso=yes \
        --addso=yes \
        --fstrans=no \
        --default \
        ninja install
)
"${SUDO[@]}" ldconfig

# FFmpegはenc.jsの音声・字幕・ソフトウェア/VAAPI/QSVオプションに合わせて構成。
ffmpeg_src="$BUILD_DIR/ffmpeg"
if ! curl --fail --location --retry 3 --output "$BUILD_DIR/ffmpeg.tar.xz" \
    "https://ffmpeg.org/releases/ffmpeg-${FFMPEG_VERSION}.tar.xz"; then
    printf '\n警告: FFmpeg公式ソースを取得できません。バージョンまたは配布URLを確認し、新しい取得先を探してください。\n' >&2
    exit 1
fi
mkdir "$ffmpeg_src"
tar -xf "$BUILD_DIR/ffmpeg.tar.xz" --strip-components=1 -C "$ffmpeg_src"

ffmpeg_options=(
    --prefix=/usr/local --bindir=/usr/local/bin
    --enable-gpl --enable-version3 --enable-gnutls
    --enable-libaom --enable-libass --enable-libfreetype --enable-libmp3lame
    --enable-libopus --enable-libdav1d --enable-libvorbis --enable-libfdk-aac --enable-libx264
    --enable-libx265 --enable-libvpx --enable-libaribb24 --enable-avisynth
    --enable-shared --enable-nonfree --disable-static --disable-doc --disable-debug
)
if [[ "$hw_mode" == vaapi || "$hw_mode" == intel ]]; then
    ffmpeg_options+=(--enable-vaapi)
fi
if [[ "$hw_mode" == intel && "$qsv_backend" == libmfx ]]; then
    ffmpeg_options+=(--enable-libmfx)
elif [[ "$hw_mode" == intel ]]; then
    vpl_version="$(pkg-config --modversion vpl)"
    if ! dpkg --compare-versions "$vpl_version" ge 2.6; then
        printf 'Intel QSV用oneVPL APIのバージョンが古すぎます: %s (必要: >= 2.6)\n' "$vpl_version" >&2
        exit 1
    fi
    ffmpeg_options+=(--enable-libvpl)
fi
# Debian/Ubuntuではpkg-configファイル名がlibaribb24.pcと異なる場合がある。
mkdir -p "$BUILD_DIR/pkgconfig"
export PKG_CONFIG_PATH="$BUILD_DIR/pkgconfig:/usr/local/lib/pkgconfig:/usr/local/lib/x86_64-linux-gnu/pkgconfig${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"
if ! pkg-config --exists libaribb24 && pkg-config --exists aribb24; then
    aribb24_pc="$(pkg-config --variable=pcfiledir aribb24)/aribb24.pc"
    if [[ -f "$aribb24_pc" ]]; then
        ln -s "$aribb24_pc" "$BUILD_DIR/pkgconfig/libaribb24.pc"
    fi
fi
(
    cd "$ffmpeg_src"
    ./configure "${ffmpeg_options[@]}"
    make -j"$(nproc)"
    "${SUDO[@]}" make install
)
"${SUDO[@]}" ldconfig

# L-SMASHのAV1 parserが必要とするobuparseを先にインストール。
obuparse="$BUILD_DIR/obuparse"
clone_source "$obuparse" --depth 1 https://github.com/dwbuiten/obuparse.git
make -C "$obuparse" -j"$(nproc)"
"${SUDO[@]}" make -C "$obuparse" install
"${SUDO[@]}" ldconfig
if [[ ! -f /usr/local/include/obuparse.h || ! -f /usr/local/lib/libobuparse.so.2 ]]; then
    printf 'obuparseのインストールを確認できません (/usr/local/include/obuparse.h, /usr/local/lib/libobuparse.so.2)。\n' >&2
    exit 1
fi

# L-SMASH本体はL-SMASH-Worksプラグインのビルド依存。
l_smash="$BUILD_DIR/l-smash"
clone_source "$l_smash" --depth 1 https://github.com/vimeo/l-smash.git
(
    cd "$l_smash"
    ./configure --prefix=/usr/local --enable-shared
    make -j"$(nproc)"
    "${SUDO[@]}" make install
)
"${SUDO[@]}" ldconfig

# Avisynth用L-SMASH-Worksプラグイン
lsmash_works="$BUILD_DIR/L-SMASH-Works"
clone_source "$lsmash_works" --depth 1 --branch 1170.0.0.0 \
    https://github.com/HomeOfAviSynthPlusEvolution/L-SMASH-Works.git
plugin_src="$lsmash_works/AviSynth"
if ! grep -qF 'last_percent != percent' "$plugin_src/lwlibav_source.cpp"; then
    printf '警告: L-SMASH-Worksの想定ソースと異なります。修正箇所を確認してください。\n' >&2
    exit 1
fi
sed -i \
    -e 's/last_percent != percent/last_percent != percent \&\& (percent == 0 || percent == 100)/' \
    -e 's/\\r/\\n/' \
    "$plugin_src/lwlibav_source.cpp"
if ! grep -qF 'last_percent != percent && (percent == 0 || percent == 100)' "$plugin_src/lwlibav_source.cpp"; then
    printf '警告: L-SMASH-Worksの互換性パッチを適用できませんでした。\n' >&2
    exit 1
fi
LDFLAGS="-Wl,-Bsymbolic" meson setup "$plugin_src/build" "$plugin_src" --prefix=/usr/local
ninja -C "$plugin_src/build" -v
"${SUDO[@]}" ninja -C "$plugin_src/build" install
"${SUDO[@]}" ldconfig

# AviSynth+向けCM解析ツール群
jls="$BUILD_DIR/JoinLogoScpTrialSetLinux"
clone_source "$jls" --depth 1 --recurse-submodules \
    https://github.com/tobitti0/JoinLogoScpTrialSetLinux.git
chapter_src="$jls/modules/chapter_exe/src"
if [[ ! -f "$chapter_src/mvec.cpp" || ! -f "$chapter_src/Makefile" ]]; then
    printf '警告: chapter_exeの想定ソースが見つからず、パッチを適用できません。\n' >&2
    exit 1
fi
for expected_patch in '_mm_load_si128' '(__m128i*)p1 +  0' '(__m128i*)p2 +  0'; do
    if ! grep -qF "$expected_patch" "$chapter_src/mvec.cpp"; then
        printf '警告: chapter_exeの想定コード "%s" が見つかりません。パッチ内容を確認してください。\n' "$expected_patch" >&2
        exit 1
    fi
done
for expected_make_setting in 'CC = gcc' '-std=gnu99'; do
    if ! grep -qF -- "$expected_make_setting" "$chapter_src/Makefile"; then
        printf '警告: chapter_exeのMakefile設定 "%s" が見つかりません。パッチ内容を確認してください。\n' "$expected_make_setting" >&2
        exit 1
    fi
done
if ! grep -qE '^CFLAGS[[:space:]]*=' "$chapter_src/Makefile"; then
    printf '警告: chapter_exeのMakefileにCFLAGS定義がありません。パッチ内容を確認してください。\n' >&2
    exit 1
fi
sed -i \
    -e 's/_mm_load_si128/_mm_loadu_si128/g' \
    -e 's/(__m128i\*)p1 +  0/(__m128i*)(p1 + 0)/g' \
    -e 's/(__m128i\*)p2 +  0/(__m128i*)(p2 + 0)/g' \
    "$chapter_src/mvec.cpp"
sed -i \
    -e 's/^CC = gcc/CC = g++/' \
    -e 's/-std=gnu99/-std=gnu++11/' \
    -e 's/-fno-tree-vectorize//g' \
    -e '/^CFLAGS[[:space:]]*=/ { /-msse2/! s/$/ -msse2/; }' \
    "$chapter_src/Makefile"
if grep -qF '_mm_load_si128' "$chapter_src/mvec.cpp" ||
    ! grep -qF '(__m128i*)(p1 + 0)' "$chapter_src/mvec.cpp" ||
    ! grep -qF '(__m128i*)(p2 + 0)' "$chapter_src/mvec.cpp" ||
    ! grep -qF 'CC = g++' "$chapter_src/Makefile" ||
    ! grep -qF -- '-std=gnu++11' "$chapter_src/Makefile" ||
    grep -qF -- '-fno-tree-vectorize' "$chapter_src/Makefile" ||
    ! grep -qE '^CFLAGS[[:space:]]*=.*[[:space:]]-msse2([[:space:]]|$)' "$chapter_src/Makefile"; then
    printf '警告: chapter_exeへの互換性パッチが正しく適用されませんでした。\n' >&2
    exit 1
fi
make -C "$chapter_src" -j"$(nproc)"
"${SUDO[@]}" install -m 0755 "$chapter_src/chapter_exe" /usr/local/bin/chapter_exe
logoframe_src="$jls/modules/logoframe/src"
make -C "$logoframe_src" -j"$(nproc)"
"${SUDO[@]}" install -m 0755 "$logoframe_src/logoframe" /usr/local/bin/logoframe
join_logo_src="$jls/modules/join_logo_scp/src"
make -C "$join_logo_src" -j"$(nproc)"
"${SUDO[@]}" install -m 0755 "$join_logo_src/join_logo_scp" /usr/local/bin/join_logo_scp

# TS解析補助
tsreadex="$BUILD_DIR/tsreadex"
clone_source "$tsreadex" --depth 1 https://github.com/xtne6f/tsreadex.git
make -C "$tsreadex" -j"$(nproc)"
"${SUDO[@]}" install -m 0755 "$tsreadex/tsreadex" /usr/local/bin/tsreadex

epgdump="$BUILD_DIR/epgdump"
clone_source "$epgdump" --depth 1 https://github.com/stz2012/epgdump.git
make -C "$epgdump" -j"$(nproc)"
"${SUDO[@]}" make -C "$epgdump" install

# DRCS字幕用 a2ac。サブモジュールも同時に取得。
arib2ass="$BUILD_DIR/arib2ass-cstyle"
clone_source "$arib2ass" --depth 1 --recurse-submodules \
    https://codeberg.org/moex3/arib2ass-cstyle.git
# a2acのMakefileは並列実行するとlibaribcaption.aの生成が競合する(ranlib時にファイルが無いエラー)ため、直列でビルドする。
make -C "$arib2ass" -j1
"${SUDO[@]}" install -m 0755 "$arib2ass/a2ac" /usr/local/bin/a2ac
"${SUDO[@]}" ldconfig

printf '\nインストール完了。確認結果:\n'
for command_name in ffmpeg ffprobe tsreadex epgdump chapter_exe logoframe join_logo_scp a2ac; do
    if command -v "$command_name" >/dev/null 2>&1; then
        printf '  %-14s %s\n' "$command_name" "$(command -v "$command_name")"
    else
        printf '  %-14s 見つかりません\n' "$command_name"
        exit 1
    fi
done

ffmpeg_buildconf="$(/usr/local/bin/ffmpeg -hide_banner -buildconf)"
ffmpeg_encoders="$(/usr/local/bin/ffmpeg -hide_banner -encoders)"
for required_option in --enable-avisynth --enable-libaribb24; do
    if ! grep -qF -- "$required_option" <<<"$ffmpeg_buildconf"; then
        printf 'FFmpegに必須オプション %s が含まれていません。\n' "$required_option" >&2
        exit 1
    fi
done
for required_encoder in libx264 libfdk_aac; do
    if ! grep -qw "$required_encoder" <<<"$ffmpeg_encoders"; then
        printf 'FFmpegに期待するエンコーダー %s がありません。\n' "$required_encoder" >&2
        exit 1
    fi
done
if [[ "$hw_mode" == vaapi || "$hw_mode" == intel ]]; then
    for required_encoder in h264_vaapi hevc_vaapi; do
        if ! grep -qw "$required_encoder" <<<"$ffmpeg_encoders"; then
            printf 'FFmpegに期待するVAAPIエンコーダー %s がありません。\n' "$required_encoder" >&2
            exit 1
        fi
    done
fi
if [[ "$hw_mode" == intel ]]; then
    for required_encoder in h264_qsv hevc_qsv; do
        if ! grep -qw "$required_encoder" <<<"$ffmpeg_encoders"; then
            printf 'FFmpegに期待するIntel QSVエンコーダー %s がありません。\n' "$required_encoder" >&2
            exit 1
        fi
    done
fi
# --- レンダーノードへのアクセス権 ---
# 遠隔接続(SSH等)ではローカルログイン時の自動付与が無く、render等のグループ所属が必要になる。
render_access=yes
render_node=''
if [[ "$hw_mode" == vaapi || "$hw_mode" == intel ]]; then
    render_access=no
    render_node="$(compgen -G '/dev/dri/renderD*' | head -n 1 || true)"
    if [[ -z "$render_node" ]]; then
        printf '警告: /dev/dri/renderD* が見つかりません。GPUドライバー/ファームウェア、仮想環境の設定を確認してください。\n' >&2
    elif render_node_accessible; then
        render_access=yes
        if [[ "$(id -u)" == 0 && -n "${SUDO_USER:-}" && "$SUDO_USER" != root ]]; then
            printf '注意: root権限で実行しているため、一般ユーザー(%s)のアクセス権は確認していません。必要なら次を実行してください: usermod -aG %s %s\n' \
                "$SUDO_USER" "$(stat -c %G "$render_node")" "$SUDO_USER"
        fi
    else
        render_group="$(stat -c %G "$render_node")"
        current_user="$(id -un)"
        render_relogin=no
        printf '\n%s にアクセスできません(グループ: %s)。\n' "$render_node" "$render_group"
        if id -nG "$current_user" | tr ' ' '\n' | grep -qx "$render_group"; then
            printf '%s は既に %s グループに登録されていますが、現在のセッションには反映されていません。\n' "$current_user" "$render_group"
            render_relogin=yes
        elif ask_yes_no "ユーザー $current_user を $render_group グループに追加しますか?" yes; then
            if "${SUDO[@]}" usermod -aG "$render_group" "$current_user"; then
                render_relogin=yes
            else
                printf '警告: グループへの追加に失敗しました。手動で実行してください: sudo usermod -aG %s %s\n' "$render_group" "$current_user" >&2
            fi
        else
            printf 'グループへの追加は行いませんでした。必要になったら次を実行してください: sudo usermod -aG %s %s\n' "$render_group" "$current_user"
        fi
        if [[ "$render_relogin" == yes ]]; then
            printf '反映するには、再ログイン(遠隔接続は接続し直し)するか、次のコマンドで新しいシェルを開いてください:\n  newgrp %s\n' "$render_group"
            printf '反映後、次のコマンドでドライバーの認識を確認できます:\n  vainfo --display drm --device %s\n' "$render_node"
        fi
    fi
fi
# --- ここまで ---
if [[ "$hw_mode" == intel && "$render_access" == yes ]]; then
    printf '\nQSVの動作テストを実行します。\n'
    if ! qsv_smoke_test; then
        printf '警告: QSVの動作テストに失敗しました。インストール自体は完了しています。\n' >&2
        qsv_recovered=no
        if [[ "$qsv_backend" == libvpl ]]; then
            printf 'libvpl(oneVPL)版のGPUランタイム(libmfx-gen)は、Tiger Lake以降のIntel GPU向けです。\n' >&2
            printf 'それ以前のGPU(Skylake〜Comet Lakeなど)でQSVを使うには、Intel Media SDKのランタイム(libmfx1)が必要です。\n' >&2
            if ! dpkg -s libmfx1 >/dev/null 2>&1 &&
                ask_yes_no 'Media SDKのランタイム(libmfx1)を導入して再テストしますか? (APTに無い場合は、Ubuntu 24.04のパッケージを署名検証つきで取得します)' yes; then
                if install_media_sdk_runtime; then
                    printf '\nQSVの動作テストを再実行します。\n'
                    if qsv_smoke_test; then
                        qsv_recovered=yes
                    else
                        printf '警告: Media SDKのランタイムを追加してもQSVの動作テストに失敗しました。\n' >&2
                    fi
                fi
            fi
        fi
        if [[ "$qsv_recovered" == yes ]]; then
            printf 'Media SDKのランタイムを追加して、QSVが利用可能になりました。\n'
        elif [[ "$intel_driver_package" == intel-media-va-driver ]]; then
            printf 'free版のiHDでは、GPUによってHEVCなど一部のエンコードが使えない場合があります。\n' >&2
            if apt_has_candidate intel-media-va-driver-non-free &&
                ask_yes_no 'non-free版 intel-media-va-driver-non-free に入れ替えて再テストしますか? (ライセンス条件を確認してください)' no; then
                install_packages intel-media-va-driver-non-free
                intel_driver_package=intel-media-va-driver-non-free
                printf '\nQSVの動作テストを再実行します。\n'
                if ! qsv_smoke_test; then
                    printf '警告: non-free版でもQSVの動作テストに失敗しました。vainfo の出力とGPU世代を確認してください。\n' >&2
                fi
            fi
        else
            printf 'vainfo の出力、GPU世代、/dev/dri/renderD* の権限を確認してください。\n' >&2
        fi
    fi
elif [[ "$hw_mode" == intel ]]; then
    printf '\nQSVの動作テストは、レンダーノードにアクセスできないためスキップしました。アクセス権の反映後に実機で確認してください。\n'
fi
# --- VAAPI動作テスト ---
if [[ ( "$hw_mode" == vaapi || "$hw_mode" == intel ) && "$render_access" == yes ]]; then
    vaapi_encoders=(h264_vaapi hevc_vaapi)
    if [[ "$gpu" == intel && "$intel_driver_package" == i965-va-driver ]]; then
        # i965世代はHEVCのハードウェアエンコードに対応しない
        vaapi_encoders=(h264_vaapi)
    fi
    printf '\nVAAPIの動作テストを実行します。\n'
    if ! vaapi_smoke_test "${vaapi_encoders[@]}"; then
        printf '警告: VAAPIの動作テストに失敗しました。インストール自体は完了しています。\n' >&2
        if [[ "$gpu" == intel && "$intel_driver_package" == intel-media-va-driver ]]; then
            printf 'free版のiHDでは、GPUによってHEVCなど一部のエンコードが使えない場合があります。\n' >&2
            if apt_has_candidate intel-media-va-driver-non-free &&
                ask_yes_no 'non-free版 intel-media-va-driver-non-free に入れ替えて再テストしますか? (ライセンス条件を確認してください)' no; then
                install_packages intel-media-va-driver-non-free
                intel_driver_package=intel-media-va-driver-non-free
                printf '\nVAAPIの動作テストを再実行します。\n'
                if ! vaapi_smoke_test "${vaapi_encoders[@]}"; then
                    printf '警告: non-free版でもVAAPIの動作テストに失敗しました。vainfo の出力とGPU世代を確認してください。\n' >&2
                fi
            fi
        else
            printf 'vainfo --display drm --device %s の出力を確認してください。AMDではカーネル/Mesa/ファームウェアの世代も影響します (dmesg | grep -i -E "amdgpu|vcn")。\n' "$render_node" >&2
        fi
    fi
elif [[ "$hw_mode" == vaapi ]]; then
    printf '\nVAAPIの動作テストは、レンダーノードにアクセスできないためスキップしました。アクセス権の反映後に実機で確認してください。\n'
fi
# --- ここまで(VAAPI) ---
if [[ "$hw_mode" == vaapi || "$hw_mode" == intel ]]; then
    printf '\nドライバーの認識確認には vainfo を使用できます: vainfo --display drm --device %s\n' "${render_node:-/dev/dri/renderD128}"
fi
if [[ "$hw_mode" == intel && "$qsv_backend" == libmfx ]]; then
    printf 'QSVはIntel Media SDK (libmfx) 版でビルドしました。新しい世代のIntel GPU(Arcなど)に対応しない場合があります。\n'
elif [[ "$hw_mode" == intel ]]; then
    printf 'libmfx-gen1.2 はIntel Gen12 (Tiger Lake) 以降向けのGPUランタイムです。それより古いIntel GPUでQSVを使う場合はIntel Media SDK系ランタイムが別途必要で、このスクリプトでは導入しません。\n'
fi
printf '\nFFmpegのビルド機能を確認しました。実機でエンコードテストしてください。\n'
