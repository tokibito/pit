# BENCH

`pit`(`puy build` の既定の release ビルド)と `git` 2.43.0 の比較。最初に今の版、その後に Puy 0.3.0 のときからの記録。

## 最終版(Puy 0.4.0)

すべての機能を入れた版(コミット f189041)を、`git` 2.43.0 と同じ機械で測り直したもの。

- リポジトリは下の「条件」と同じもの(`bench/make_history.pas` で 1 万コミット、1000 ファイル。`git gc` の後でパックは 13 MB、commit-graph あり)。
  「3 万件」は `bench/make_history.pas -- 30000 1000`。
- Intel Xeon 2.30 GHz 4 コア、Linux、ファイルはページキャッシュに載った状態。
- どの操作も 3 回のうちの最短。書く操作は毎回新しい写しで行った。経過時間と CPU 時間(ユーザー + システム、子プロセスを含む)。
  CPU 時間が経過時間より長い所は複数コアを使っている。ほかの作業も動いている機械なので、1 割ほどは揺れる。
- 設定は既定(`GIT_CONFIG_GLOBAL=/dev/null`、署名なし)。

| 操作 | git 経過 | git CPU | pit 経過 | pit CPU | 比(CPU) |
| --- | ---: | ---: | ---: | ---: | ---: |
| 起動(`--version`) | 1 ms | 1 ms | 46 ms | 45 ms | 41.3 |
| `status` | 11 ms | 11 ms | 88 ms | 88 ms | 8.1 |
| `log --oneline`(1 万件) | 41 ms | 41 ms | 387 ms | 386 ms | 9.4 |
| `log`(1 万件) | 46 ms | 45 ms | 506 ms | 505 ms | 11.2 |
| `log --oneline --graph` | 43 ms | 42 ms | 586 ms | 586 ms | 13.8 |
| `log -n 10 -p` | 8 ms | 8 ms | 87 ms | 86 ms | 11.3 |
| `log --oneline -- ファイル` | 36 ms | 36 ms | 636 ms | 634 ms | 17.6 |
| `rev-list --count HEAD` | 6 ms | 5 ms | 85 ms | 84 ms | 15.6 |
| `rev-list HEAD~5000..HEAD` | 5 ms | 5 ms | 110 ms | 110 ms | 24.2 |
| `rev-list --objects HEAD` | 108 ms | 108 ms | 1.55 s | 1.55 s | 14.4 |
| `diff HEAD~100 HEAD` | 25 ms | 25 ms | 198 ms | 197 ms | 8.0 |
| `blame ファイル` | 45 ms | 44 ms | 2.29 s | 2.29 s | 51.9 |
| `grep 語` | 6 ms | 11 ms | 223 ms | 222 ms | 20.4 |
| `ls-tree -r HEAD` | 4 ms | 3 ms | 77 ms | 77 ms | 22.5 |
| `ls-files -s` | 2 ms | 1 ms | 58 ms | 58 ms | 39.0 |
| `merge-base HEAD HEAD~9000` | 6 ms | 5 ms | 108 ms | 108 ms | 20.3 |
| `switch --detach HEAD~5000` | 59 ms | 58 ms | 312 ms | 311 ms | 5.3 |
| `switch main` | 66 ms | 65 ms | 329 ms | 328 ms | 5.0 |
| `add`(1 ファイル) | 10 ms | 9 ms | 80 ms | 80 ms | 8.4 |
| `commit`(1 ファイル) | 13 ms | 13 ms | 59 ms | 59 ms | 4.6 |
| `add`(新しい 1000 ファイル) | 55 ms | 54 ms | 142 ms | 142 ms | 2.6 |
| `commit`(新しい 1000 ファイル) | 20 ms | 20 ms | 92 ms | 92 ms | 4.6 |
| `clone`(`file://`) | 1.12 s | 1.65 s | 4.64 s | 5.26 s | 3.2 |
| `repack -a -d` | 388 ms | 373 ms | 3.61 s | 3.59 s | 9.6 |
| `repack -a -d -f` | 1.04 s | 1.92 s | 6.86 s | 11.11 s | 5.8 |
| `index-pack`(13 MB) | 942 ms | 1.46 s | 1.44 s | 2.41 s | 1.7 |
| `fsck` | 474 ms | 474 ms | 4.72 s | 4.72 s | 10.0 |
| 3 万件: `log --oneline` | 129 ms | 129 ms | 1.13 s | 1.13 s | 8.8 |
| 3 万件: `rev-list --count HEAD` | 22 ms | 22 ms | 167 ms | 166 ms | 7.7 |
| 3 万件: `rev-list HEAD~5000..HEAD` | 6 ms | 6 ms | 123 ms | 123 ms | 21.0 |

短い操作の比が大きいのは、`pit` の起動に CPU 約 46 ms かかるから(`git` は 1 ms)。ほとんどが 14.8 MB の実行ファイルの読み込みで、
プログラムの大きさに比例する。`status` や `add` の仕事そのものは 10 〜 40 ms。

### 機能の追加と速さ

機能を統合する前(コミット 5196f4e、実行ファイル 12.9 MB)、統合した直後(5cabdda)、手直しの後(f189041)の CPU 時間(5 〜 7 回の最短)。
起動だけで統合の前より約 20 ms 増えていて、どの行にも含まれる。

| 操作 | git | 統合前 | 統合直後 | 手直し後 |
| --- | ---: | ---: | ---: | ---: |
| 起動(`--version`) | 1 ms | 26 ms | 46 ms | 46 ms |
| 3 万件: `log --oneline` | 127 ms | 1060 ms | 1562 ms | 1134 ms |
| 3 万件: `log` | 150 ms | 1382 ms | 2270 ms | 1482 ms |
| 3 万件: `rev-list HEAD` | 26 ms | 208 ms | 610 ms | 231 ms |
| 3 万件: `rev-list --count HEAD` | 18 ms | 149 ms | 228 ms | 157 ms |
| `rev-list HEAD~5000..HEAD` | 4 ms | 95 ms | 163 ms | 113 ms |
| `rev-list --objects HEAD` | 106 ms | 1581 ms | 1742 ms | 1576 ms |
| `log --oneline -- ファイル` | 35 ms | 560 ms | 657 ms | 657 ms |
| `status` | 3 ms | 38 ms | 59 ms | 60 ms |
| `diff HEAD~100 HEAD` | 24 ms | 170 ms | 199 ms | 199 ms |
| `ls-tree -r HEAD` | 4 ms | 52 ms | 77 ms | 76 ms |

| 直したこと | 効果 |
| --- | --- |
| コミットごとにオプションの名前の一覧を分けて探していたのを、最初に 1 回だけ調べる | `rev-list HEAD` 610 → 約 280 ms |
| 履歴を歩くとき、親の名前は聞かれたときにだけ作る。親が 1 つのときは配列を作らずに進む | `rev-list` が統合前と同じ |
| コミットの作者、メッセージなどは、聞かれたときにだけ本文から取り出す | 下の項目と合わせて `log --oneline` 1562 → 1134 ms |
| 名前の短縮と読み出しで、パックの索引を 2 度引かない | 上に含む |
| 日付、メールの対応表、メッセージの字下げで、要らない文字列を作らない | `log` 2270 → 1482 ms |
| 属性(`.gitattributes`)のないディレクトリのファイルは、規則を調べずに通す | `switch`、`show --stat` で 1000 ファイルあたり約 10 〜 40 ms |

残っている差(起動を除く): `log` と `log --oneline`(約 5 %)、パスを指定した `log`(約 15 %)、多くのファイルを書く `switch`
(約 28 ms)。メモ、対応表、属性、履歴の簡略化の規則が増えた分。`blame`(git の 50 倍)は手を付けていない。

## 最初の版(Puy 0.3.0)

### 条件

- 1 万コミット、1000 ファイル(3 階層、1 ファイル 20 〜 120 行)、オブジェクト約 9 万個、パック 13 MB。
  `bench/make_history.pas` が決まったシードで作る `git fast-import` 用のストリームから作り、`git gc` した。
- Intel Xeon 2.30 GHz 4 コア、Linux、ファイルはページキャッシュに載った状態。
- 読むだけの操作は 3 回のうち最短、書く操作は 1 回の時間。プロセスの起動を含む(`pit` の起動は約 2 ms)。

```
puy build
puy run bench/make_history.pas -- 10000 1000 | git -C big fast-import
PUY_PROFILE=1 dist/linux-x64/pit log --oneline   # ビルドした実行ファイルのプロファイル
```

### 結果

| 操作 | git | pit(最初) | pit(改善後) | 比 |
| --- | ---: | ---: | ---: | ---: |
| `status` | 5 ms | 143 ms | 69 ms | 13 |
| `log --oneline`(1 万件) | 43 ms | 788 ms | 641 ms | 15 |
| `log -n 10 -p` | 9 ms | 116 ms | 84 ms | 9 |
| `log --oneline -- ファイル` | 37 ms | 4102 ms | 1347 ms | 37 |
| `rev-list --count HEAD` | 7 ms | 629 ms | 558 ms | 82 |
| `diff HEAD~100 HEAD` | 26 ms | 381 ms | 257 ms | 10 |
| `ls-tree -r HEAD` | 5 ms | 132 ms | 61 ms | 13 |
| `ls-files -s` | 3 ms | 27 ms | 26 ms | 9 |
| `merge-base HEAD HEAD~9000` | 8 ms | 583 ms | 498 ms | 62 |
| `switch --detach HEAD~5000`(約 1000 ファイル) | 72 ms | 676 ms | 643 ms | 9 |
| `add`(1 ファイル) | 13 ms | 74 ms | 57 ms | 4 |
| `commit`(1 ファイル) | 16 ms | 89 ms | 70 ms | 4 |
| `add`(新しい 1000 ファイル) | 66 ms | 172 ms | 182 ms | 3 |
| `commit`(新しい 1000 ファイル) | 23 ms | 65 ms | 52 ms | 2 |
| `repack -a -d` | 0.46 s | 9.5 s | 5.5 s | 12 |
| `clone`(ローカル、パックの作成と索引付け) | 1.3 s | 14.4 s | 8.8 s | 7 |
| `index-pack`(13 MB) | 0.91 s | 測っていない | 3.2 s | 4 |
| `fsck` | 0.85 s | 16.9 s | 7.3 s | 9 |

`rev-list`、`merge-base`、`log` の `git` は、`git gc` が書いた commit-graph を使う。このときの `pit` は使わず、コミットを
1 つずつ展開して読むので、比が大きい。できたパックの大きさは `git` と 0.1 % も違わない
(どちらも `git gc` のデルタを引き継ぐ)。

書く操作の比が小さいのは、時間の多くがファイルの読み書きだから。履歴を大量に読む操作ほど、
Pascal で書いた処理と小さな zlib の展開の割合が増える。

## Puy 0.4.0 への移行

外部コマンドの呼び出しをなくし、`ZDecompress` と `TArray.Copy` を使うようにした後の比較。上の表とは別の機械
(Xeon 2.60 GHz 4 コア)なので、同じ機械で 0.3.0 の版も測り直した。リポジトリの条件は同じ。

| 操作 | git | pit(0.3.0) | pit(0.4.0) |
| --- | ---: | ---: | ---: |
| `status` | 5 ms | 97 ms | 79 ms |
| `log --oneline`(1 万件) | 57 ms | 967 ms | 511 ms |
| `log -n 10 -p` | 10 ms | 119 ms | 85 ms |
| `log --oneline -- ファイル` | 56 ms | 1793 ms | 1296 ms |
| `rev-list --count HEAD` | 11 ms | 835 ms | 387 ms |
| `diff HEAD~100 HEAD` | 31 ms | 353 ms | 231 ms |
| `ls-tree -r HEAD` | 6 ms | 82 ms | 73 ms |
| `ls-files -s` | 3 ms | 38 ms | 34 ms |
| `merge-base HEAD HEAD~9000` | 9 ms | 734 ms | 326 ms |
| `switch --detach HEAD~5000` | 98 ms | 994 ms | 543 ms |
| `add`(1 ファイル) | 4 ms | 90 ms | 41 ms |
| `commit`(1 ファイル) | 106 ms | 71 ms | 73 ms |
| `add`(新しい 1000 ファイル) | 69 ms | 217 ms | 209 ms |
| `commit`(新しい 1000 ファイル) | 103 ms | 99 ms | 93 ms |
| `repack -a -d` | 0.68 s | 8.4 s | 6.3 s |
| `clone`(ローカル) | 1.8 s | 11.1 s | 8.5 s |
| `fsck` | 測っていない | 10.8 s | 9.5 s |

書く操作は 1 回だけの計測なので、数割は揺れる。

## プロファイルから分かったこと

この節の数字は 0.3.0 のときのもの。

`puy run --profile` と、ビルドした実行ファイルの `PUY_PROFILE=1` を使った。関数ごとの自己時間、
累計、呼び出し回数がすぐに出るので、原因はどれも数分で見つかった。

最初の `log --oneline -- ファイル`(4.9 秒、計測の負荷込み):

```
            self            total    calls  function
  537 ms   10.9%  4031 ms   81.9%   307029  Pit.Changes.CompareTrees
  517 ms   10.5%   521 ms   10.6%    68685  System.ZLib.TZDecompressionStream.Create
  446 ms    9.1%   581 ms   11.8%    68685  System.ZLib.TZDecompressionStream.StartMember
  388 ms    7.9%  1051 ms   21.4%    68685  System.ZLib.TZDecompressionStream.Read
  366 ms    7.4%   834 ms   16.9%    58903  Pit.Objects.ParseTree
```

| 直したこと | 効果 |
| --- | --- |
| パスを指定した `log` で、関係のないディレクトリのツリーを読まない | 4.1 s → 1.3 s(下の項目も含む) |
| 小さなデルタの zlib を Pascal で直接展開する(固定ハフマンと無圧縮のブロックだけ。このパックの 65 %) | `status` と `ls-tree` が約半分 |
| デルタの適用で、出力の配列へ直接書く。64 バイト以上はストリームの `Read` で写す | 同上 |
| 16 進の名前を文字列にせずバイトから読む。略称は索引の前後の名前だけと比べる | `log` 788 ms → 641 ms |
| 既存のデルタの種類と大きさを、中身を作らずに求める。中身はデルタを探すときだけ読む | `repack` 9.5 s → 5.5 s |
| `index-pack` でデルタを土台から順にたどり、同じ物を 2 度作らない。索引の並べ替えは 64 ビットの数で行う | `clone` 14.4 s → 8.8 s |
| `fsck` を `index-pack` と同じ 1 回の走査にする | 16.9 s → 7.3 s |

残っている主な時間:

- コミットの展開。1 個 約 200 バイトなのに 25 〜 30 µs かかり、`rev-list` の半分近くを占める。
  動的ハフマンのブロックなので Pascal での直接展開は速くならない(FRICTION.md F-05)。
- バイトごとのループ。release ビルドで 1 バイト 4 〜 10 ns。ツリーの解析とデルタの適用に効く。
- `status` の HEAD のツリーの読み込み。(その後、索引の TREE 拡張を使うようにした)
- すべて 1 コアで動く。`Puy.Isolates` で分けることは試していない。
