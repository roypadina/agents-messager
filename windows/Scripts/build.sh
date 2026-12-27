#!/usr/bin/env bash
set -euo pipefail

windows_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
configuration=Release
out=
for arg in "$@"; do
    case "$arg" in
        --test) configuration=Debug ;;
        -*) echo "Usage: $0 [--test] [out]" >&2; exit 2 ;;
        *)
            [[ -z "$out" ]] || { echo "Usage: $0 [--test] [out]" >&2; exit 2; }
            out="$arg"
            ;;
    esac
done

if [[ -z "$out" ]]; then
    out="$windows_dir/../dist/windows"
    [[ "$configuration" != Debug ]] || out="$out-test"
fi
mkdir -p -- "$out"
out="$(cd -- "$out" && pwd)"
stage="$(mktemp -d "$out/.package.XXXXXX")"
trap 'rm -rf -- "$stage"' EXIT

app="$stage/Agents Messager"
market="$app/claude-marketplace"
zip_name=Agents-Messager-win-x64.zip

cd "$windows_dir"
publish=(-c "$configuration" -r win-x64 --self-contained -v q -m:1 --disable-build-servers
         -p:DebugType=None -p:DebugSymbols=false -p:CopyOutputSymbolsToPublishDirectory=false)

dotnet publish src/App/App.csproj "${publish[@]}" -o "$app" \
    -p:PublishSingleFile=false -p:PublishTrimmed=false -p:PublishReadyToRun=false
dotnet publish src/Cli/Cli.csproj "${publish[@]}" -o "$stage/cli" \
    -p:PublishSingleFile=true -p:PublishTrimmed=true -p:PublishReadyToRun=true \
    -p:IncludeNativeLibrariesForSelfExtract=true -p:InvariantGlobalization=false \
    -p:JsonSerializerIsReflectionEnabledByDefault=false

bash Scripts/make-plugin.sh "$market"
[[ -f "$market/.claude-plugin/marketplace.json" && -d "$market/plugin" ]] || {
    echo "The Claude marketplace is missing from the package." >&2
    exit 1
}
mkdir -p "$market/plugin/bin"
cp "$stage/cli/agents-messager.exe" "$market/plugin/bin/"
cp install/install.ps1 install/uninstall.ps1 install/README.md "$app/"
find "$app" -type f -iname '*.pdb' -delete

(
    cd "$stage"
    zip -q -r "$zip_name" 'Agents Messager'
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$zip_name" > SHA256SUMS
    else
        shasum -a 256 "$zip_name" > SHA256SUMS
    fi
)

rm -rf -- "$out/Agents Messager"
mv -f -- "$app" "$stage/$zip_name" "$stage/SHA256SUMS" "$out/"
echo "$out/$zip_name"
