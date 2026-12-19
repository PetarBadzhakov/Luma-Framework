#!/bin/sh
# Packages a Luma game mod, as "package.ps1" does on Windows (the same zip, from the same files): the mod's dxgi.dll at
# the root plus a "Luma/" folder (the shaders mount, filtered to this project), with the project-level (Core/Textures)
# folders only included when the project opts in via UseLumaFastNoise, plus the runtime DLLs the project needs
# (d3dcompiler_47.dll, NGX DLSS and the FidelityFX DX12 dlls for FSR 4 when opted in) and their licenses.
#
# POSIX sh. The zip is written with "cmake -E tar" (CMAKE selects the cmake to use).
#
#   Scripts/package.sh -Project "Final Fantasy XV" -Config Development-Release -Platform x64
#   Scripts/package.sh -Project "Metro Redux" -Config Publishing-Release -Platform x64
set -eu

fail() {
	echo "package.sh: $*" >&2
	exit 1
}

project=
config=Development-Release
platform=x64
out_dir=
addon_path=
while [ $# -gt 0 ]; do
	[ $# -ge 2 ] || fail "$1 needs a value"
	case $1 in
	-Project) project=$2 ;;
	-Config) config=$2 ;;
	-Platform) platform=$2 ;;
	-OutDir) out_dir=$2 ;;
	-AddonPath) addon_path=$2 ;;
	*) fail "unknown option $1 (use -Project, -Config, -Platform, -OutDir, -AddonPath)" ;;
	esac
	shift 2
done
case $config in
Development-Debug | Development-Release | Test-Release | Publishing-Release) ;;
*) fail "-Config must be Development-Debug, Development-Release, Test-Release or Publishing-Release" ;;
esac
case $platform in
x64 | Win32) ;;
*) fail "-Platform must be x64 or Win32" ;;
esac

repo=$(cd "$(dirname "$0")/.." && pwd)

project_dir=
for rel in "Source/Games/$project" "Source/Games/_$project" "Source/$project"; do
	if [ -d "$repo/$rel" ]; then
		project_dir=$repo/$rel
		break
	fi
done
[ -n "$project_dir" ] || fail "Project folder not found (or no vcxproj): Source/Games/$project"
# The vcxproj filename doesn't always match the display name (e.g. _Template, _Generic Mod)
vcxproj=
for file in "$project_dir"/*.vcxproj; do
	if [ -f "$file" ]; then
		vcxproj=$file
		break
	fi
done
[ -n "$vcxproj" ] || fail "Project folder not found (or no vcxproj): $project_dir"

# Feature opt-ins, mirroring the CI scan
enabled() {
	if grep -q -i -E "<$1>[[:space:]]*true[[:space:]]*</$1>" "$vcxproj"; then echo true; else echo false; fi
}
use_fast_noise=$(enabled UseLumaFastNoise)
use_dxp=$(enabled UseLumaDXP)
use_ngx=$(enabled UseLumaNGX)
use_fsr=$(enabled UseLumaFSR)
use_fsr4=false
if $use_fsr; then use_fsr4=$(enabled UseLumaFSR4); fi
use_xess=$(enabled UseLumaXeSS)
use_sr_bridge=false
if [ "$platform" = Win32 ]; then use_sr_bridge=$(enabled UseLumaSRBridge); fi
echo "Opt-ins: UseLumaFastNoise=$use_fast_noise UseLumaDXP=$use_dxp UseLumaNGX=$use_ngx UseLumaFSR4=$use_fsr4 UseLumaXeSS=$use_xess UseLumaSRBridge=$use_sr_bridge"

# Locate the mod's dxgi.dll. CMake's package targets pass the exact build output (-AddonPath); standalone runs look in
# the solution output, "Binaries/<platform>-<config>/<ProjectName>/".
addon=
if [ -n "$addon_path" ] && [ -f "$addon_path" ]; then
	addon=$addon_path
else
	for name in "${project_dir##*/}" "$project" "_$project"; do
		if [ -f "$repo/Binaries/$platform-$config/$name/dxgi.dll" ]; then
			addon=$repo/Binaries/$platform-$config/$name/dxgi.dll
			break
		fi
	done
fi
[ -n "$addon" ] || fail "dxgi.dll not found for '$project' (build the project first)"
echo "Using mod: $addon"

# Zip name, mirroring the CI
zip_name="Luma-$project"
case $config in
Test-Release) zip_name="$zip_name-Test" ;;
Development-Release) zip_name="$zip_name-Dev" ;;
Development-Debug) zip_name="$zip_name-Dev-Dbg" ;;
esac
if [ "$platform" = Win32 ]; then zip_name="$zip_name-x32"; fi
zip_name=$(printf '%s' "$zip_name" | tr ' ' '_').zip

# Temp staging dir (unique per run, in the system temp so interrupted builds don't pollute the repo tree)
staging=$(mktemp -d "${TMPDIR:-/tmp}/Luma-Package-XXXXXX")
trap 'rm -rf "$staging"' EXIT
trap 'exit 1' HUP INT TERM

licenses=$staging/Licenses
mkdir "$licenses"
cp "$repo/LICENSE.md" "$licenses/Luma-LICENSE.md"
while read -r name source; do
	cp "$repo/$source" "$licenses/$name"
done <<'EOF'
Dear-ImGui.txt Luma2/External/imgui/LICENSE.txt
Glaze.txt Luma2/External/glaze/LICENSE
Font-Awesome.txt Luma2/External/Fonts/FontAwesome/LICENSE.txt
IconFontCppHeaders.txt Luma2/External/Fonts/FontAwesome/IconFontCppHeaders.LICENSE.txt
SafetyHook.txt Source/External/safetyhook/LICENSE
Zydis.txt Source/External/zydis/LICENSE
Zycore.txt Source/External/zydis/dependencies/zycore/LICENSE
stb.txt Source/External/stb/LICENSE
EOF
if ! grep -q -i -E '<UseLumaNVAPI>[[:space:]]*false[[:space:]]*</UseLumaNVAPI>' "$vcxproj"; then
	cp "$repo/Source/External/NVAPI/License.txt" "$licenses/NVAPI.txt"
fi
if $use_fsr; then
	cp "$repo/Source/External/FidelityFX/FidelityFX/host/backends/dx12/license.txt" "$licenses/FidelityFX-SDK.txt"
fi
if $use_dxp; then
	if [ "$platform" = Win32 ]; then triplet=x86-windows; else triplet=x64-windows; fi
	dxp=$project_dir/vcpkg_installed/$triplet/$triplet/share/dxp
	[ -d "$dxp" ] || dxp=$project_dir/vcpkg_installed/$triplet/share/dxp
	mkdir "$licenses/DXP"
	cp "$dxp/copyright" "$dxp/ThirdPartyNotices.txt" "$licenses/DXP/"
fi
if [ -f "$project_dir/THIRD_PARTY_NOTICES.txt" ]; then
	cp "$project_dir/THIRD_PARTY_NOTICES.txt" "$licenses/"
fi
mkdir "$staging/Luma"

# Copies a shaders mount into "Luma/<mount>": its shaders (and the headers some include, e.g. Deus Ex Mankind Divided's
# "shared.h"), recipes and textures, without compiled ".cso" dumps, "Unused", "Dev" and "Sample" folders, this project's
# "Dump*" folders, or Global's "Textures" unless the project uses FastNoise. Excluded folders are never entered. Names
# match in any case, as on Windows.
stage_shaders() {
	mount=$1
	source=$repo/Shaders/$mount
	[ -d "$source" ] || return 0
	echo "Staging shaders: $mount"
	set -- . -type d \( -name '[Uu][Nn][Uu][Ss][Ee][Dd]' -o -name '[Dd][Ee][Vv]' -o -name '[Ss][Aa][Mm][Pp][Ll][Ee]' \) -prune
	if [ "$mount" = "$project" ]; then set -- "$@" -o -type d -name '[Dd][Uu][Mm][Pp]*' -prune; fi
	if [ "$mount" = Global ] && ! $use_fast_noise; then set -- "$@" -o -type d -path './[Tt][Ee][Xx][Tt][Uu][Rr][Ee][Ss]' -prune; fi
	(cd "$source" && find "$@" -o -type f -print) | while IFS= read -r file; do
		file=${file#./}
		case $file in
		*.[Cc][Ss][Oo]) continue ;;
		*.[Hh][Ll][Ss][Ll] | *.[Hh][Ll][Ss][Ll][Ii] | *.[Hh] | *.[Rr][Ee][Cc][Ii][Pp][Ee].[Yy][Mm][Ll]) ;;
		[Tt][Ee][Xx][Tt][Uu][Rr][Ee][Ss]/* | */[Tt][Ee][Xx][Tt][Uu][Rr][Ee][Ss]/*) ;;
		*) continue ;;
		esac
		destination=$staging/Luma/$mount/$file
		mkdir -p "${destination%/*}"
		cp "$source/$file" "$destination"
	done
}
# Only the three package mounts. Never enumerate other games or descend into this game's Dump directories.
stage_shaders Global
stage_shaders Includes
case $project in
Global | Includes) ;;
*) stage_shaders "$project" ;;
esac

# Runtime DLLs (dxcompiler.dll is intentionally not shipped: Luma only uses the SM5 recipe path, which is native —
# DXC/DXIL is only needed once SM6 is used)
if [ "$platform" = Win32 ]; then
	d3dcompiler=$repo/Shaders/Decompiler/d3dcompiler_47_x32.dll
else
	d3dcompiler=$repo/Shaders/Decompiler/d3dcompiler_47.dll
fi
if [ -f "$d3dcompiler" ]; then
	cp "$d3dcompiler" "$staging/Luma/"
	cp "$repo/Scripts/WindowsShaderCompilerNotice.txt" "$licenses/"
fi
# The SR bridge's x64 helper (a Luma.sln project, built next to the Win32 addons), which loads the dlls below
if $use_sr_bridge; then
	helper=$repo/Binaries/Win32-$config/Luma-Upscaler.exe
	[ -f "$helper" ] || fail "Luma-Upscaler.exe not found: $helper (build the \"SR Bridge Helper\" project)"
	cp "$helper" "$staging/"
fi
if $use_ngx || $use_sr_bridge; then
	# ZIPs are distributable, including ZIPs of Development builds.
	cp "$repo/Source/External/NGX/bin/rel/nvngx_dlss.dll" "$staging/"
	cp "$repo/Luma2/External/Streamline/NVIDIA-RTX-SDK-LICENSE.txt" "$licenses/"
fi
# FSR 4 loads them from next to the addon (x64 only), and so does the SR bridge's helper
if { $use_fsr4 && [ "$platform" != Win32 ]; } || $use_sr_bridge; then
	cp "$repo/Source/External/FidelityFX/bin/"*.dll "$staging/"
	cp "$repo/Source/External/FidelityFX/bin/FidelityFX_LICENSE.md" "$licenses/"
fi
# XeSS loads them from next to the addon (x64 only), and so does the SR bridge's helper
if { $use_xess && [ "$platform" != Win32 ]; } || $use_sr_bridge; then
	cp "$repo/Source/External/XeSS/bin/libxess.dll" "$repo/Source/External/XeSS/bin/libxess_dx11.dll" "$staging/"
	cp "$repo/Source/External/XeSS/LICENSE.txt" "$licenses/XeSS_LICENSE.txt"
	cp "$repo/Source/External/XeSS/third-party-programs.txt" "$licenses/XeSS_third-party-programs.txt"
fi

# The mod at the zip root, as the game loads it
cp "$addon" "$staging/dxgi.dll"

# Zip — next to the mod by default
if [ -z "$out_dir" ]; then
	case $addon in
	*/*) out_dir=${addon%/*} ;;
	*) out_dir=. ;;
	esac
fi
mkdir -p "$out_dir"
zip_path=$(cd "$out_dir" && pwd)/$zip_name
rm -f "$zip_path"
(cd "$staging" && "${CMAKE:-cmake}" -E tar cf "$zip_path" --format=zip -- *)
echo "Packaged: $zip_path"
