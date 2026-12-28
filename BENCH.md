# BENCH

`pit`(Puy 0.3.0、`puy build` の既定の release ビルド)と `git` 2.43.0 の比較。

## 条件

- 1 万コミット、1000 ファイル(3 階層、1 ファイル 20 〜 120 行)、オブジェクト約 9 万個、パック 13 MB。
  `bench/make_history.pas` が決まったシードで作る `git fast-import` 用のストリームから作り、`git gc` した。
- Intel Xeon 2.30 GHz 4 コア、Linux、ファイルはページキャッシュに載った状態。
- 読むだけの操作は 3 回のうち最短、書く操作は 1 回の時間。プロセスの起動を含む(`pit` の起動は約 2 ms)。

```
puy build
puy run bench/make_history.pas -- 10000 1000 | git -C big fast-import
PUY_PROFILE=1 dist/linux-x64/pit log --oneline   # ビルドした実行ファイルのプロファイル
```

## 結果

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

`rev-list`、`merge-base`、`log` の `git` は、`git gc` が書いた commit-graph を使う。`pit` は使わず、コミットを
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
- `status` の HEAD のツリーの読み込み。索引の TREE 拡張を使えば省ける。
- すべて 1 コアで動く。`Puy.Isolates` で分けることは試していない。
