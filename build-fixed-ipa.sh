#!/usr/bin/env bash

set -euo pipefail

script_dir=$(cd "$(dirname "$0")" && pwd)
source_ipa="$1"

input_sha256=$(shasum -a 256 "$source_ipa" | awk '{print $1}')
if [[ "$input_sha256" != 'b7eba04a7ccf957a7530e65164b33f6cb7151827160de37ff11b775f6cef332d' ]]; then
    echo "error: expected input IPA SHA-256 b7eba04a7ccf957a7530e65164b33f6cb7151827160de37ff11b775f6cef332d, got $input_sha256" >&2
    exit 1
fi

firmware_url='https://updates.cdn-apple.com/2018/ios/091-74855-20180709-81396E0E-7C1C-11E8-A003-A75B544C24EB/iPhone_4.7_11.4.1_15G77_Restore.ipsw'
firmware_path="$script_dir/cache/iPhone_4.7_11.4.1_15G77_Restore.ipsw"
library_path="$script_dir/cache/libstdc++.6.dylib"
output_ipa="$script_dir/boz-v1.3.5-mp.ipa"
server_host='boz-online.xubi.org'
minimum_ios_version='12.0'
linked_ios_sdk_version='13.0'
microphone_usage_description='The game may use the microphone for voice communication during multiplayer.'
launch_storyboard_source="$script_dir/assets/LaunchScreen.storyboard"
fullscreen_fix_source="$script_dir/src/BOZFullscreenFix.m"
fullscreen_fix_install_name='@executable_path/Frameworks/BOZFullscreenFix.dylib'

staging_dir="$script_dir/tmp"
rm -rf -- "$staging_dir"
mkdir -p "$staging_dir"

if [[ ! -f "$library_path" ]]; then
    mkdir -p "$(dirname "$firmware_path")"
    if [[ ! -f "$firmware_path" ]]; then
        curl -q -L --output "$firmware_path.partial" "$firmware_url"
        mv "$firmware_path.partial" "$firmware_path"
    fi

    cache_output="$staging_dir/cache"
    raw_library_output="$staging_dir/library-raw"
    decoded_library_output="$staging_dir/library-decoded"
    mkdir -p "$cache_output" "$raw_library_output" "$decoded_library_output"

    ipsw extract --dyld --dyld-arch arm64 --output "$cache_output" "$firmware_path"
    cache_path=$(find "$cache_output" -name dyld_shared_cache_arm64 -print -quit)
    ipsw dyld extract "$cache_path" libstdc++.6.dylib --output "$raw_library_output"
    ipsw dyld extract "$cache_path" libstdc++.6.dylib --slide --output "$decoded_library_output"
    raw_library=$(find "$raw_library_output" -name libstdc++.6.dylib -print -quit)
    decoded_library=$(find "$decoded_library_output" -name libstdc++.6.dylib -print -quit)

    xcrun clang++ -std=c++17 -O2 \
        -o "$staging_dir/reconstruct-rebases" \
        "$script_dir/tools/macho_reconstruct_cache_rebases.cpp"
    xcrun clang++ -std=c++17 -O2 \
        -o "$staging_dir/rewrite-dylib-id" \
        "$script_dir/tools/macho_rewrite_dylib_id.cpp"

    "$staging_dir/reconstruct-rebases" "$raw_library" "$decoded_library"
    "$staging_dir/rewrite-dylib-id" "$decoded_library" \
        /usr/lib/libstdc++.6.dylib @rpath/libstdc++.6.dylib
    "$script_dir/tools/macho_merge_data_segments.py" "$decoded_library"

    mkdir -p "$(dirname "$library_path")"
    cp "$decoded_library" "$library_path"
    chmod 755 "$library_path"
fi

unzip -q "$source_ipa" -d "$staging_dir/package"

app_dir="$staging_dir/package/Payload/blackops.app"
executable_path="$app_dir/blackops"
thin_executable="$staging_dir/blackops.arm64"

lipo "$executable_path" -thin arm64 -output "$thin_executable"
mv "$thin_executable" "$executable_path"
chmod 755 "$executable_path"

"$script_dir/tools/replace_binary_string.py" "$executable_path" \
    codboh-iphone-lobby.prod.demonware.net:3074 "$server_host:3074" \
    --expected-count 1 --padding space
"$script_dir/tools/replace_binary_string.py" "$executable_path" \
    codboh-iphone-auth.prod.demonware.net:3074 "$server_host:3074" \
    --expected-count 1 --padding space
"$script_dir/tools/replace_binary_string.py" "$executable_path" \
    codboh-iphone.stun.demonware.net "$server_host" \
    --expected-count 1 --padding space
"$script_dir/tools/replace_binary_string.py" "$executable_path" \
    $'OnlineAccount=GC\r\nEnableGC=1\r\n' $'OnlineAccount=GENERIC\r\n#    \r\n' \
    --expected-count 1 --padding nul
"$script_dir/tools/replace_binary_string.py" "$executable_path" \
    MatchmakingSearchAndPublishMode=0 MatchmakingSearchAndPublishMode=1 \
    --expected-count 1 --padding nul
"$script_dir/tools/replace_binary_string.py" "$executable_path" \
    $'ShowToolsMenu=0\r\nDebugDisplay=""\r\n' \
    $'OnlineUseGameCenterMM=0\r\n#      \r\n' \
    --expected-count 1 --padding nul
"$script_dir/tools/replace_binary_string.py" "$executable_path" \
    FrontendMemoryWarningLevel=33000000 FrontendMemoryWarningLevel=0 \
    --expected-count 1 --padding space

old_s3e_seed=$(python3 "$script_dir/tools/s3e_data.py" get-seed "$executable_path")
"$script_dir/tools/patch_binary_bytes.py" "$executable_path" 0x9f44 \
    fc6fbda9 c0035fd6
"$script_dir/tools/patch_binary_bytes.py" "$executable_path" 0xbf338 \
    f657bda9f44f01a9 60008052c0035fd6
python3 "$script_dir/tools/patch_multiplayer_addresses.py" "$executable_path"
python3 "$script_dir/tools/s3e_data.py" reencrypt "$executable_path" \
    --old-seed "$old_s3e_seed"

mkdir -p "$app_dir/Frameworks"
cp "$library_path" "$app_dir/Frameworks/libstdc++.6.dylib"
chmod 755 "$app_dir/Frameworks/libstdc++.6.dylib"
install_name_tool -change /usr/lib/libstdc++.6.dylib \
    @executable_path/Frameworks/libstdc++.6.dylib "$executable_path"

xcrun --sdk iphoneos clang -arch arm64 -miphoneos-version-min="$minimum_ios_version" \
    -fobjc-arc -Os -dynamiclib \
    -framework CoreGraphics -framework Foundation -framework UIKit \
    -Wl,-dead_strip -Wl,-install_name,"$fullscreen_fix_install_name" \
    -o "$app_dir/Frameworks/BOZFullscreenFix.dylib" \
    "$fullscreen_fix_source"
python3 "$script_dir/tools/macho_add_dylib.py" \
    "$executable_path" "$fullscreen_fix_install_name"
python3 "$script_dir/tools/macho_set_ios_version.py" "$executable_path" \
    --minimum "$minimum_ios_version" --sdk "$linked_ios_sdk_version"

xcrun ibtool --compile "$app_dir/LaunchScreen.storyboardc" \
    "$launch_storyboard_source" \
    --target-device iphone \
    --target-device ipad \
    --minimum-deployment-target "$minimum_ios_version"
plutil -replace UILaunchStoryboardName -string LaunchScreen \
    "$app_dir/Info.plist"
plutil -replace MinimumOSVersion -string "$minimum_ios_version" \
    "$app_dir/Info.plist"
plutil -insert NSMicrophoneUsageDescription -string "$microphone_usage_description" \
    "$app_dir/Info.plist"
plutil -remove CFBundleResourceSpecification \
    "$app_dir/Info.plist"

rm -rf -- "$app_dir/_CodeSignature"
rm -f -- "$app_dir/CodeResources"
rm -f -- "$app_dir/ResourceRules.plist"
find "$staging_dir/package" \( -name .DS_Store -o -name '._*' \) -delete

rm -f -- "$output_ipa"
(
    cd "$staging_dir/package"
    COPYFILE_DISABLE=1 zip -qry -X -y "$output_ipa" Payload
)
rm -rf -- "$staging_dir"

printf 'created %s\n' "$output_ipa"
