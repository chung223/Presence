#!/bin/zsh
# App Store 的 iPhone 截圖（6.9 吋）：用開發版示範模式在模擬器上拍，每種語言 7 張。
# 輸出到 metadata/screenshots/iphone-6.9/<語言>/，去掉透明通道（App Store Connect 不收）。
# 用法：scripts/store-screenshots.sh [--duo] [語言…]（App Store 的語言代碼，不指定就全部重拍）
# --duo 拍 iPhone Duo 的外螢幕（1398×2034，App Store 的 APP_IPHONE_DUO），輸出到 metadata/screenshots/iphone-duo/<語言>/。
# 內接硬碟空間不夠時用 PRESENCE_BUILD_ROOT 建置到別的地方（跟 localization.py 一樣，底下是 build.noindex）。
# 新開機的 Duo 模擬器是合上的；內螢幕要在 Device Hub 按 Open 才拍得到（simctl 沒有開合的指令），這裡不拍。
# 手錶截圖要用真的手錶拍（這台 Mac 沒裝 watchOS 模擬器）：手錶裝開發版、抬起手腕讓螢幕亮著，
# devicectl device process launch … -- -PresenceDemo YES -AppleLanguages "(語言)"，再 devicectl device capture screenshot。
set -euo pipefail
cd "$(dirname "$0")/.."

if [[ ${1:-} == --duo ]]; then
    shift
    name="Presence Shots Duo"; type=iPhone-Duo; runtime=iOS-27-1; folder=iphone-duo
else
    name="Presence Shots 6.9"; type=iPhone-18-Pro-Max; runtime=iOS-27-0; folder=iphone-6.9
fi
# PRESENCE_SHOTS_SIM=<UDID>：用現有的模擬器拍，不另外建（例如共用的 iPhone Duo）
sim=${PRESENCE_SHOTS_SIM:-$(xcrun simctl list devices available | grep "$name" | grep -oE "[0-9A-F-]{36}" | head -1 || true)}
if [[ -z $sim ]]; then
    sim=$(xcrun simctl create "$name" com.apple.CoreSimulator.SimDeviceType.$type \
        com.apple.CoreSimulator.SimRuntime.$runtime)
fi
xcrun simctl boot "$sim" 2>/dev/null || true
xcrun simctl bootstatus "$sim" -b >/dev/null
sleep 10  # 剛開機時主畫面還沒好，馬上啟動 App 會截到主畫面

derived=${PRESENCE_BUILD_ROOT:-.}/build.noindex/sim
xcodebuild -project Presence.xcodeproj -scheme PresenceRemote -destination "platform=iOS Simulator,id=$sim" \
    -derivedDataPath "$derived" build -quiet
xcrun simctl install "$sim" "$derived/Build/Products/Debug-iphonesimulator/PresenceRemote.app"
xcrun simctl status_bar "$sim" override --time "9:41" --dataNetwork wifi --wifiMode active --wifiBars 3 \
    --cellularMode active --cellularBars 4 --batteryState charged --batteryLevel 100

# 鍵盤第一次出現時，滑動輸入的教學會蓋住下半個畫面
for domain in com.apple.Preferences com.apple.keyboard.preferences com.apple.keyboard.ContinuousPath; do
    xcrun simctl spawn "$sim" defaults write $domain DidShowContinuousPathIntroduction -bool true
done

# 剛裝好的第一次啟動比較慢（實測約 5 秒才有畫面），先空跑一次，不然第一張會拍到空白
xcrun simctl launch "$sim" com.chung.presence.remote -PresenceDemo YES >/dev/null
sleep 8
xcrun simctl terminate "$sim" com.chung.presence.remote 2>/dev/null || true

langs=($@)
(( $#langs )) || langs=(zh-Hant en-US ja ko zh-Hans de-DE fr-FR es-ES)
# 畫面:要不要有 Pro（主畫面拍沒買的樣子，卡片上有 PRO 標記）
shots=(near:NO presenter:YES trackpad:YES typing:YES locked:NO paused:NO onboarding:NO)
for lang in $langs; do
    case $lang in
        zh-Hant) apple=zh-Hant; locale=zh_TW; keyboard='zh_Hant-Zhuyin@sw=Zhuyin;hw=US' ;;
        en-US) apple=en; locale=en_US; keyboard='en_US@sw=QWERTY;hw=US' ;;
        ja) apple=ja; locale=ja_JP; keyboard='ja_JP-Kana@sw=Kana;hw=US' ;;
        ko) apple=ko; locale=ko_KR; keyboard='ko_KR@sw=Korean;hw=US' ;;
        zh-Hans) apple=zh-Hans; locale=zh_CN; keyboard='zh_Hans-Pinyin@sw=Pinyin;hw=US' ;;
        de-DE) apple=de; locale=de_DE; keyboard='de_DE@sw=QWERTZ-German;hw=German' ;;
        fr-FR) apple=fr; locale=fr_FR; keyboard='fr_FR@sw=AZERTY-French;hw=French' ;;
        es-ES) apple=es; locale=es_ES; keyboard='es_ES@sw=QWERTY-Spanish;hw=Spanish' ;;
    esac
    out=metadata/screenshots/$folder/$lang
    mkdir -p $out
    rm -f $out/0*.png  # 畫面換過順序時，舊的檔名不會被蓋掉
    i=0
    for shot in $shots; do
        i=$((i + 1))
        state=${shot%%:*}; pro=${shot##*:}
        demo=$state; typing=NO
        if [[ $state == typing ]]; then demo=trackpad; typing=YES; fi
        xcrun simctl terminate "$sim" com.chung.presence.remote 2>/dev/null || true
        xcrun simctl launch "$sim" com.chung.presence.remote -PresenceDemo YES -PresenceDemoState $demo \
            -PresenceDemoTyping $typing -trackpadGuideSeen NO -AppleKeyboards "(\"$keyboard\")" \
            -PresencePro $pro -AppleLanguages "($apple)" -AppleLocale "$locale" >/dev/null
        sleep 8  # 簡報畫面是全螢幕蓋上來的，等太短會拍到滑到一半（Duo 上常發生）
        xcrun simctl io "$sim" screenshot --display=primary $out/raw.png >/dev/null 2>&1
        ffmpeg -v error -y -i $out/raw.png -pix_fmt rgb24 $out/0$i-$state.png
        rm $out/raw.png
    done
    echo "$out"
done

xcrun simctl status_bar "$sim" clear
