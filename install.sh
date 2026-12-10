#!/bin/zsh
# テストとビルドを行い、/Applications の LidAwake を入れ替えて起動し直す。初回のインストールにも使える。
set -euo pipefail

cd "$(dirname "$0")"
DEST="/Applications/LidAwake.app"
BINARY="$DEST/Contents/MacOS/LidAwake"

./test.sh > /dev/null || { echo "テストが失敗したため、入れ替えを取りやめました。./test.sh で確かめてください。" >&2; exit 1; }
./build.sh > /dev/null

# 動いているアプリは、終了の手続きを通さずに止める。終了の手続きを通すとスリープ防止が OFF に
# 戻るので、設定を変えずに入れ替えるためにこうしている。起動し直したアプリは起動時の決まりに
# 従うので、タイマーは数え直しになり、バッテリー駆動中なら抜いたあとの待ち時間が始まる。
if pkill -f "$BINARY"; then
    for _ in {1..30}; do
        pgrep -f "$BINARY" > /dev/null || break
        sleep 0.1
    done
fi

rm -rf "$DEST"
ditto build/LidAwake.app "$DEST"
open "$DEST"
echo "入れ替えました: $DEST"
