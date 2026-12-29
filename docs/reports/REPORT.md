# REPORT

Puy(Object Pascal)だけで Git 互換のコマンドライン・ツール `pit` を書いた結果。Puy 0.3.0 で書き始め、0.4.0 で
SHA-256、Windows と macOS、主要なコマンドのほとんどまで広げた。
本体は約 9 万 9 千 行、テストは約 1 万 5 千 行。比較に使った `git` は 2.43.0。

## まとめ

- **Puy は、Git のほぼ全体に当たる規模の道具を書くのに使える。** 約 110 のコマンド、SSH と HTTP の通信、署名、reftable まで、
  外部のライブラリなしで 1 つの実行ファイルに収まった。
- **同じソースがそのまま 3 つの OS で動く。** Linux の上で Windows と macOS の実行ファイルを作れ、OS による違いは
  `src/Pit/Platform.pas` と数か所に収まった。CI で、同じ 505 件のテストが Linux、macOS、Windows のすべてで成功している。
- **いちばん困るのは起動時間。** 起動にかかる時間がプログラムの大きさに比例し、`pit` では何もしなくても CPU を約 46 ms 使う
  (F-23)。短い命令を何度も呼ぶ道具では、これが時間の半分以上になる。Puy への要望の 1 番目。
- **速度は `git` にまだ及ばない**(`BENCH.md`)。対話して使える速さだが、大きな履歴全体を読む操作は遅い。
- **`git` との不一致は残っている**(下の「既知の不一致」)。乱数テストで見つかる差は直してきたが、見つかっていないものもあると
  考えたほうがよい。大事なリポジトリで使う前には、控えを取ること。

書き心地で良かった点:

- 型検査と、代入前の読み取りの検査(E2000、E2001)が、書きかけの誤りを実行前に見つける。メッセージが直し方まで書いてある。
- ビルドが 1 〜数秒。約 10 万行になっても変わらず、`git` と並べて試す繰り返しが速い。
- `Puy.Process` と `Puy.Tasks` で、双方向のパイプ(ssh、長く動くフィルター、gpg)を詰まらせずに扱える。5 MB の往復が数行で書ける。
- `TParallel.Map` に関数と配列を渡すだけで複数コアを使える。メモリーを共有しないので、直列の処理をそのまま移せた。
- `THTTPClient`、TLS、zlib、ハッシュ、ソケットが標準で揃い、Git の通信がすべて標準ライブラリだけで書けた。
- `puy test`(並列、シード、絞り込み)、`puy fmt`、`PUY_PROFILE=1` が最初から揃っている。プロファイラーで、遅い所はどれも 1 回で分かった。
- 止まらないプログラムを SIGTERM で止めると、動いていた場所が関数名と行番号で出る。無限ループの場所がすぐに分かった。

## 対応範囲

リポジトリの形式: SHA-1 と SHA-256、loose オブジェクト、パック v2(OFS / REF デルタ)、索引 v1(読むだけ)と v2、multi-pack-index、
`.rev`、`.mtimes`、commit-graph(chain、世代番号、Bloom フィルター)、index v2 〜 v4(TREE、REUC、split と sparse は読むだけ)、
packed-refs、reftable、reflog、alternates、浅い履歴、部分クローン、worktree、`rebase-merge`、`rebase-apply`、`sequencer`、bisect、
rerere の状態。途中まで `git` で進めた操作を `pit` で続けられ、逆もできる。

| 分野 | コマンド |
| --- | --- |
| 基本 | `init` `add`(`-p` `-i`) `rm` `mv` `status` `commit`(`-p` `--fixup` `--squash` `--trailer` `-S`) `stash` `clean` `reset` `config`(`include`、エイリアス) |
| 表示 | `log`(`--graph` `-S` `-G` `-L` `--follow` `-g` ほか) `show` `diff`(`--word-diff` `-w` `--color-moved` `--no-index` ほか) `blame` `annotate` `grep` `shortlog` `describe` `name-rev` `show-branch` `whatchanged` `range-diff` `cherry` |
| 分岐 | `branch` `switch` `checkout` `restore` `tag`(`-s` `-v`) `reflog` `worktree` `sparse-checkout` `notes` `replace` |
| 統合 | `merge`(ort、octopus、ours、resolve、subtree) `cherry-pick` `revert` `rebase`(`-i` `-r` `--autosquash` `--autostash` `--update-refs` ほか) `rerere` `bisect` `merge-tree` `merge-file` `merge-base` |
| 通信 | `clone` `fetch` `pull` `push` `remote` `ls-remote` `submodule` `bundle` `upload-pack` `receive-pack` `credential` `credential-store` `credential-cache` |
| パッチ | `apply` `am` `format-patch` `mailinfo` `mailsplit` `patch-id` `request-pull` `archive` `interpret-trailers` `stripspace` `check-mailmap` |
| 署名と属性 | `verify-commit` `verify-tag` `check-attr` `check-ignore` `hook` |
| 保守 | `gc` `maintenance` `repack` `prune` `prune-packed` `pack-refs` `refs` `fsck` `commit-graph` `multi-pack-index` `count-objects` `pack-objects` `index-pack` `unpack-objects` `verify-pack` |
| 配管 | `cat-file` `hash-object` `ls-files` `ls-tree` `update-index` `read-tree` `write-tree` `commit-tree` `checkout-index` `diff-tree` `diff-index` `diff-files` `rev-parse` `rev-list` `for-each-ref` `show-ref` `update-ref` `symbolic-ref` `check-ref-format` `fast-export` `fast-import` `mktree` `mktag` `var` `column` |

- **通信**: HTTP(S)、ssh、`git://`、パス、バンドル。プロトコル v0 と v2。認証情報ヘルパー、`.netrc`、プロキシ、`url.*.insteadOf`。
  `store` と `cache` のヘルパーは内蔵なので、`git` がなくても使える。
- **フック**: クライアント側とサーバー側の主なもの。`core.hooksPath`。
- **属性**: 改行の変換、`filter`(git-lfs 3.8.1 で確認)、`ident`、`working-tree-encoding`、差分とマージのドライバー、`export-ignore` など。
- **署名**: OpenPGP と ssh。作成と検証。x509 は書いてあるが、証明書がなく動かしていない。

オプションは主なものだけ。結果に影響するのに対応していないものは、無視せず `unknown option` で断る(D-17)。

対応しないもの:

- 通信: ファイルを置いただけの HTTP サーバー(dumb プロトコル)、`remote-xxx` ヘルパー、`daemon`、署名付き push、`--bundle-uri`、
  Basic 以外のプロキシ認証。Windows では `credential-cache` が使えない(`git` と同じ)。
- 形式: パックのビットマップ(読み飛ばす)、split index と sparse index の書き込み、2 GiB を超える 1 つのオブジェクト(D-08)、
  UTF-8 でないファイル名(F-03)。
- フック: `proc-receive`、`fsmonitor-watchman`、p4 と sendemail のもの。
- コマンド: `gui` `gitk` `send-email` `svn` `p4` `cvs*` `instaweb` `daemon` `http-backend` `filter-branch` `difftool` `mergetool` `fsmonitor` など。

## 確かめ方

- 決まった操作のテスト: 同じ操作を `git` と `pit` に行い、出力、参照、索引、作業ツリー、reflog を比べる。
  日時を固定しているので、コミットの名前まで一致する。`PIT_TEST_FORMAT=sha256 puy test` で、全部を SHA-256 で行える。
- 乱数の操作列: シードごとに 40 手。両者を交互に使う操作と `git fsck --strict` を含む。失敗したシードは回帰テストに入れた。
  グラフ、差分、blame、grep、書式、通信(浅い履歴など)にも、それぞれ乱数の入力で比べるテストがある。
- 通信: 同じ機械の中で `git http-backend`、`git upload-pack`、`pit` 自身を相手に確かめた。外部では、GitHub の公開リポジトリの
  clone(全部、`--depth 1`、`--filter=blob:none`)と fetch を確かめた。GitHub への push と、非公開リポジトリは試していない。
- 3 つの OS: `.github/workflows/ci.yml` が、Ubuntu 24.04(x64)、macOS 15(arm64)、Windows Server 2025(x64)で全テストを動かす。
  どれも `git` 2.43.0 と比べる。ほかの組み合わせ(Linux と Windows の arm64、macOS の x64)は、ビルドできることだけを確かめた。
- reftable: `git` 2.43 が読めないので、別の場所に入れた `git` 2.56 と読み書きを確かめた。

最終版の結果: `puy test` は 505 件すべて成功(3 つの OS で SHA-1、Linux で SHA-256 も)。
乱数テスト(最終版の近く。その後の変更は `--no-optional-locks` とテストだけ):

| 操作 | シード | 差があったもの |
| --- | --- | ---: |
| 従来の操作(`--merges --packs --more --wider`) | 8101 〜 8132 | 0 / 32 |
| 新しいコマンド(`--newer --merges`、SHA-256、stash なし) | 9101 〜 9140 | 0 / 40 |
| 新しいコマンド(`--newer --merges`、SHA-1) | 9001 〜 9100 | 14 / 100 |

新しいコマンドの差は 0 ではない。14 件を見た範囲では、`pit` だけが内容を失うものはなかった。多くは下の「既知の不一致」に当たるが、
9043 だけは原因を突き止めていない(同じコミットを何度も並べた `rebase -i` の後で HEAD が違う)。
この乱数テストで、中断(`--abort`)、`stash`、`switch`、`clean` などが未追跡ファイルやコミット前の変更を失う不具合が
多数見つかり、すべて直した。`tests/Pit/Keeping_test.pas` が見張っている。

## 既知の不一致

結果が変わるもの:

- **種類の違うファイル(通常のファイルとリンク)の衝突とリネームが重なったマージ**で、リネーム先の選び方が違うことが
  ある(シード 1227。未解決)。
- **ハンクの位置**: 同じ長さの差分が複数あるとき、`git` と違う位置を選ぶことがある。内容は正しく、`git apply` で適用できる。
- **時計の狂った履歴**で、除くコミット(`^X`)とパスを組み合わせると、`rev-list` と `log` の結果が約 1 % で違う。
- `blame --ignore-rev` で無視したコミットの行の行き先、`-s subtree` がパスの指定なしで選ぶディレクトリは、選び方が文書になく、
  違うことがある。
- ファイルとディレクトリが入れ替わる衝突(`stash pop`、autostash など)で、索引に残る段階(stage)の項目とその名前。
- `am -3` は `git` 2.43 が古いマージを使うので、種類の違うファイルの衝突の結果が違う。
- `squash` や `fixup` の列の間に `drop` があるときの、途中のコミットのメッセージと reflog。
- `bisect skip` の後に選ぶコミットは、乱数の作り方が違うので一致しない。
- `update-ref --stdin` は、全部を調べてから 1 つずつ書く。files 形式で途中で割り込まれると、一部だけ変わることがある。

表示や手順だけの違い:

- `fsck` の dangling、`name-rev --all`、`show-branch --more`、`blame --incremental` の並び順。
- 使い方の誤りの長い説明は出さない。`hint:` の行は主なものだけ。長いヒントとヘルプは `pit` 独自の文面(D-30)。
- TLS の証明書の検証が設定で無効になっていると、`git` は何も言わないが、`pit` は 1 行の警告を出す(D-31)。
- reference-transaction と post-index-change のフックを呼ぶ回数。
- zip、tar.gz、バイナリーパッチの圧縮後のバイト列(中身は同じ)。tar は 1 バイトも違わない。
- `reset --keep` は、内容が同じで日時だけ変わったファイルを `git` のように断らない。

`git` 2.43.0 に合わせなかったもの(`git` の動作が危険か、明らかな誤り):

- `git mv -k` は、移動先の親ディレクトリがないと作業ツリーのファイルを消す。`pit` は何もしない(D-16)。
- `git` は、`merge` が断られたときに、追跡中のファイルの場所に作ったディレクトリを消す。`pit` は残す(D-14)。
- `git tag -s` は、ssh の署名に失敗しても署名のないタグを作って成功する。`pit` は失敗させる。
- SHA-256 のリポジトリで `git stash` は失敗する。`pit` は動く。
- `core.ignorecase` の環境で、綴りの大文字小文字だけが違う参照を作るのを断る(`git` では片方が消える)。
- `checkout -B` と `switch -C` は、ほかの worktree で使っているブランチなら断る(新しい `git` と同じ)。

逆に、`git` に合わせたため安全とは言えない動作が 1 つある。両側に同じ内容のリネーム先があると、片側の編集が
衝突にならずに消える(D-15)。

同じリポジトリへ同時に書いても、成功した変更は失われない(D-18)。`git` のロックファイルも尊重するので、相手が `git` でも同じ。

## OS による違い

| | Linux、macOS | Windows |
| --- | --- | --- |
| 実行ビットとリンク | ファイルのとおり | 索引の値を保つ(`core.filemode=false`、`core.symlinks=false`)。リンクは中身がリンク先の普通のファイルになる |
| 変更の見落とし | ctime で、日時を保った変更も分かる | 日時と大きさが同じ変更は分からない(`git` も同じ) |
| フック、エディター、`!` のエイリアス | `sh` | PATH か Git for Windows の `sh`。ないときは、コマンドを直接動かす |
| 設定 | `/etc/gitconfig`、`~/.gitconfig` | `C:\Program Files\Git\etc\gitconfig`、`%USERPROFILE%\.gitconfig`(`HOME` があればそちら) |

## FRICTION のまとめ(重要度順)

詳細と再現コードは `FRICTION.md`。番号は見つけた順。0.3.0 で見つけた F-01 〜 F-20 のうち、F-01、F-02、F-04、F-06、F-09、
F-15 〜 F-18、F-20 は 0.4.0 で解消した(F-05 と F-19 は一部)。以下は 0.4.0 に残っているもの。

### 直ると効果が大きい

| 番号 | 内容 | 影響 |
| --- | --- | --- |
| F-23 | 起動時間がプログラムの大きさに比例する | `status` などの小さな操作の時間の半分以上。`pit` 側では減らせない |
| F-22 | 溜めた標準出力が、子プロセスの出力や接続待ちより先に出ない | 出力の順が入れ替わり、サーバーでは互いに待ち続ける。別々の作業で 4 回当たった。`TCommand` と `Accept` が先に書き出すか、文書にあるとよい |
| F-24 | `TShared<TBytes>.Value` を引数に渡すと全体が写される | 複数コアの効果が消える。気付く手がかりがない |
| F-27 | ループの中の動的配列が前の回の中身を持ち越す | 警告なしに結果が変わる。未初期化の検査から `SetLength` が漏れている |

### できることが減る

| 番号 | 内容 | 影響 |
| --- | --- | --- |
| F-03 | UTF-8 でないファイル名を扱えない | そのファイルを含むリポジトリを扱えない |
| F-31 | 正規表現に後方参照と先読みがない | `grep -P` のために照合器を自作した |
| F-34 | 日本語などの古い文字コードがない | Shift_JIS、EUC-JP、ISO-2022-JP の変換を自作した |
| F-35 | 標準入力以外の端末をエコーなしで読めない | 標準入力がパイプのとき、パスワードを聞けない |
| F-37、F-38 | 子プロセスの `1>&2` と、`#!` のないスクリプト | フックの扱いに小さな迂回が要る |

### 誤りの元になる

F-26(1 文字で始めた変数が `Char` になる。何度も当たった)、F-28(添字の関数が配列を伸ばす)、F-29(自分を呼ぶ匿名メソッドが
解放されない)、F-30(実装部の循環参照)、F-32(`roMultiLine` と `\r`)。

### 書きにくいが、すぐ避けられる

F-07、F-08、F-10 〜 F-14、F-19、F-25、F-33、F-36、F-39 〜 F-44。

提案を 1 つだけ選ぶなら、起動時の読み込みを速くすること(F-23)。使う関数だけを後から読む、検査済みの形で埋め込む、などが考えられる。
