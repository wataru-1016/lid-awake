# LidAwake

LidAwake は、Mac の蓋を閉じてもスリープさせたくないときに使うメニューバーアプリです。

## ビルドとインストール

ビルドには Swift 6 が使える Xcode または Command Line Tools が必要です。使う Mac にリポジトリをクローンし、そのディレクトリで以下を実行します。

```sh
./build.sh &&
  test ! -e /Applications/LidAwake.app &&
  ditto build/LidAwake.app /Applications/LidAwake.app &&
  open /Applications/LidAwake.app
```

`build.sh` は `build/LidAwake.app` を作ります。コピーのコマンドは初回インストール用です。

## 使い方

- メニューバーの月アイコンをクリックし、「ON にする」を選ぶとスリープを防止します。通常のスリープ設定に戻すには「OFF にする」を選びます。
- 「時間が経ったら OFF に戻す」では、1・2・4・8 時間のタイマーを設定できます。
- 「電源アダプタをつないだら自動で ON にする」は初期設定で無効です。有効にすると、電源アダプターをつないだときと、つないだ状態でアプリを起動したときにスリープを防止します。つないだまま手動で OFF にした場合は、次につなぎ直すまで OFF のままです。
- 「電源アダプタを抜いたら OFF に戻す」は初期設定で有効です。電源アダプターからバッテリー駆動に切り替わると解除します。電源の状態は 30 秒ごとに確認します。
- バッテリー駆動中は、残量が 20% を下回ると解除します。

タイマー・アダプターの取り外し・バッテリー残量による自動 OFF には、以下の権限設定が必要です。アダプターの接続による自動 ON には、ON にするときも管理者認証を省略する設定が必要です。

## 自動 OFF とパスワードなしの切り替え

通常、手動で ON・OFF を切り替えるときは macOS の管理者認証が必要です。自動 OFF を使う場合は、対象ユーザーに `pmset` のスリープ防止を解除するコマンドだけを認証なしで実行する権限を設定できます。

1. ターミナルで `id -un` を実行し、対象ユーザーの名前を確認します。
2. `sudo visudo -f /private/etc/sudoers.d/lidawake` で設定ファイルを開きます。既に設定がある場合は、内容を確認して該当する行を編集します。
3. 下のいずれか 1 行を追加します。`YOUR_USERNAME` は `id -un` の結果に置き換えてください。

自動 OFF に必要な解除だけを許可する場合

```sudoers
YOUR_USERNAME ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 0
```

ON にするときも管理者認証を省略する場合

```sudoers
YOUR_USERNAME ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 0, /usr/bin/pmset -a disablesleep 1
```

保存したら `sudo visudo -c` で構文を確認します。次のコマンドを実行し、対象のコマンドが `NOPASSWD` の行に表示されることを確認します。

```sh
sudo -k -n -l
```

権限を取り消す場合は、同じファイルを `visudo` で開き、追加した行を削除します。
