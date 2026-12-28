# FRICTION

Puy 0.3.0 で `pit` を書いていて見つけた不具合、不足している API、書きにくい点と、0.4.0 での状態。
見つけた順に番号を振る。重要度順のまとめは `REPORT.md` にある。

- 種類: **不足**(API や機能がない) / **不具合**(仕様か挙動がおかしい) / **性能** / **書きにくさ**
- 影響: 高(外部コマンドや大きな迂回が必要) / 中(迂回できるが手間か損失がある) / 低
- 再現コードは `puy run ファイル` でそのまま動く。コンパイルエラーになるものは、その旨を書いた

## 0.4.0 での状態

再現コードをすべて 0.4.0 で動かして確かめた。本文は 0.3.0 のときの記述のまま残す。

| 番号 | 状態 | 0.4.0 で使えるもの、`pit` での対応 |
| --- | --- | --- |
| F-01 | 解消 | `TFile.GetInfo`、`SetPermissions`、`CreateSymLink`、`GetSymLinkTarget`。`find`、`chmod`、`ln` を呼ばなくなった |
| F-02 | 解消 | `fmCreateNew` が調べるのと作るのを 1 回で行う。ロックファイルの隙がなくなった |
| F-03 | 残る | |
| F-04 | 解消 | `TArray.Copy<T>`(1 回 約 0.2 µs)。16 バイト以上で使う |
| F-05 | 一部 | `ZDecompress` は 300 バイトで約 3 µs になった。`TZDecompressionStream` は 20 µs 以上のまま(下の F-21) |
| F-06 | 解消 | `TEncoding.Latin1`、`GetEncoding(28591)`。`pit` は自作の関数のまま |
| F-07 | 残る | メッセージが `KeyEquals` を教えるようになった |
| F-08 | 残る | |
| F-09 | 解消 | |
| F-10 | 残る | |
| F-11 | 残る | |
| F-12 | 残る | |
| F-13 | 残る | |
| F-14 | 残る | |
| F-15 | 解消 | 2 万回の追加が 2 ms |
| F-16 | 解消 | `[AfterDoubleDash]`。`pit` は `-3` なども扱うので自作の `TArgs` のまま |
| F-17 | 解消 | |
| F-18 | 解消 | `THashCRC32`。自作の CRC-32 を消した |
| F-19 | 一部 | 2 つの変数は交換できないが、メッセージが正しい形を示すようになった |
| F-20 | 解消 | `TArray.Contains<T>`、`StrToInt64Def` |

## F-01 不足・高: ファイルの実行ビット、シンボリックリンク、inode、ctime を扱う API がない

`TFile.GetAttributes` にあるのは読み取り専用、ディレクトリ、リンクかどうかだけ。mode の取得と
変更、リンク先の取得、リンクの作成、`lstat` の dev / ino / ctime / uid / gid がない。
Git の `100755` と `120000` はこれなしでは扱えない。

```pascal
program F01;
uses System.IOUtils;
begin
  TFile.WriteAllText('f01.sh', '#!/bin/sh');
  // faReadOnly, faDirectory, faSymLink, faNormal しかない
  WriteLn(TFileAttribute.faNormal in TFile.GetAttributes('f01.sh'));
  TFile.Delete('f01.sh');
end.
```

迂回: `find -printf`、`chmod`、`ln -s` を `Puy.Process` で呼ぶ(`src/Pit/Files.pas`)。

ctime がないことは、不便なだけでなく誤りの元にもなる。更新日時を保ったまま書き換えたファイル(`cp -p` など)を
見分けられず、`pit` は一時、変更を見落としていた。`find -cnewer` で補っている(DECISIONS.md D-06)。

## F-02 不足・高: ファイルを排他的に作れない

`TFileMode.fmCreateNew` は「存在を調べてから作る」実装で、`O_CREAT | O_EXCL` ではない。
調べてから作るまでに別のプロセスが作ると、両方が成功する。ロックファイルに使えない。

```pascal
program F02;
uses System.IOUtils, System.SysUtils;
begin
  TFile.Open('f02.lock', TFileMode.fmCreateNew).Close;
  try
    TFile.Open('f02.lock', TFileMode.fmCreateNew).Close;
  except
    on E: Exception do WriteLn(E.ClassName, ': ', E.Message);
  end;
  TFile.Delete('f02.lock');
end.
```

上の例は期待どおりに失敗する。問題は、2 つのプロセスが同時に実行した場合で、標準ライブラリの
実装(`System.IOUtils/TFile.Implementation.inc` の `PathExists` の後の `OpenToWrite`)から分かる。
迂回: なし。競合の窓が残ることを受け入れた。

## F-03 不足・中: UTF-8 でないファイル名を扱えない

ファイル名は `string` だけで、`ListDirectory` は正しくないバイトを U+FFFD に変える。
その名前では開くことも消すこともできない。Linux の Git は任意のバイト列を許す。

```pascal
program F03;
uses System.SysUtils, Puy.Process;
begin
  TCommand.Create('sh').Args(['-c', 'mkdir f03; printf x > "f03/$(printf ''a\377'')"']).Output;
  for var E in TFileSystem.Host.ListDirectory('f03') do
    WriteLn(FileExists('f03/' + E.Name)); // FALSE
  TCommand.Create('rm').Args(['-r', 'f03']).Output;
end.
```

## F-04 不足・中: 配列の一部を写す手続きが公開されていない

Delphi の `Move` や `TArray.Copy` に当たるものがない。標準ライブラリの内部には `BytesCopy` があるが、
外からは使えない。`Copy` とスライスは新しい配列を作るので、既存のバッファの途中には書けない。

```pascal
program F04;
var A, B: TArray<Byte>;
begin
  A := [1, 2, 3];
  B := [0, 0, 0, 0];
  Move(A, B, 3); // E0700: undeclared identifier `Move`
end.
```

迂回: `TMemoryStream.WriteBuffer`(1 回 約 0.4 µs)か、1 バイトずつのループ(約 4 ns/バイト)。

## F-05 性能・中: 小さなデータの zlib が 1 回 20 〜 40 µs かかる

300 バイトの圧縮も展開も、`ZCompress` / `ZDecompress` で約 40 µs、ストリームを直接使っても
約 25 µs。毎回 32 KiB の作業領域を作り直すためと思われる。Git のオブジェクトはほとんどが 1 KiB 未満で、
数万個を読む処理ではここが支配的になる。展開器を使い回す API がない。

```pascal
program F05;
uses System.Diagnostics, System.SysUtils, System.ZLib;
begin
  var Plain: TBytes;
  SetLength(Plain, 300);
  for var I := 0 to 299 do Plain[I] := I * 7 and 255;
  var Packed_: TBytes;
  ZCompress(Plain, Packed_);
  var Watch := TStopwatch.StartNew;
  for var I := 1 to 10000 do ZDecompress(Packed_, Plain);
  WriteLn(Watch.ElapsedMilliseconds / 10:0:1, ' us');
end.
```

## F-06 書きにくさ・中: バイト列を 1 文字 1 バイトの文字列にできない

`TEncoding.GetEncoding(28591)`(Latin-1)は `ENotSupportedException`。UTF-8 でないファイルを行に分けるには
自分でループを書く必要がある。

```pascal
program F06;
uses System.SysUtils;
begin
  WriteLn(TEncoding.GetEncoding(28591).GetString([65, 255])); // ENotSupportedException
end.
```

## F-07 書きにくさ・低: 動的配列どうしを `=` で比べられない

`TBytes` の内容の比較が `E0703` になる。`KeyEquals(A, B)` なら比べられるが、エラーメッセージは
それを教えない。

```pascal
program F07;
var A, B: TArray<Byte>;
begin
  A := [1];
  B := [1];
  WriteLn(KeyEquals(A, B)); // TRUE
  WriteLn(A = B); // E0703
end.
```

## F-08 書きにくさ・中: コレクションだけが参照カウントでない

`TStream` や `TCommand` は最後の参照で解放されるのに、`TList<T>`、`TDictionary<K, V>`、
`THashSet<T>`、`TStringBuilder` は `Free` が必要で、`try..finally` が増える。
戻り値にすると所有者が分かりにくい。

```pascal
program F08;
uses System.Classes, System.Generics.Collections;
begin
  WriteLn(TMemoryStream.InheritsFrom(TRefObject));  // TRUE
  WriteLn(TList<Integer>.InheritsFrom(TRefObject)); // FALSE
end.
```

迂回: 参照カウントの `TVec<T>` を作った。辞書は `try..finally` で囲む。

## F-09 書きにくさ・低: 配列の定数を `for..in` に直接書けない

```pascal
program F09;
begin
  for var S in ['a', 'b'] do // E0729: cannot infer the type of an array constructor
    WriteLn(S);
end.
```

迂回: 型を付けた変数か定数に入れる。

## F-10 書きにくさ・低: 使わない `out` の値を捨てる書き方がない

`var Id: TOid;` を渡して戻り値だけを見ると、毎回 `W0001` の警告が出る。

```pascal
program F10;
uses System.SysUtils;
begin
  var Unused: Integer; // W0001: unused variable
  WriteLn(TryStrToInt('12', Unused));
end.
```

## F-11 書きにくさ・低: `TArray<string>` の引数に既定値を付けられない

`TProc` やクラスの引数には `= nil` を付けられるのに、動的配列では `E0738` になる。

```pascal
program F11;
procedure Show(const Items: TArray<string> = nil); // E0738
begin
  WriteLn(Length(Items));
end;
begin
  Show;
end.
```

## F-12 書きにくさ・低: コンストラクターから同じクラスの別のコンストラクターを呼べない

```pascal
program F12;
type
  T = class(TRefObject)
    constructor Create; overload;
    constructor Create(A: Integer); overload;
  end;
constructor T.Create;
begin
  Create(1); // E0747: a constructor must be called on a class
end;
constructor T.Create(A: Integer);
begin
  inherited Create;
end;
begin
  T.Create;
end.
```

迂回: 共通の処理を `Init` に出す。

## F-13 書きにくさ・低: 終わらないループの後を到達できると判断する

`while True do` も `repeat..until False` も、`Exit(値)` でしか抜けないのに `E2001` になる。
使われない `Result := ...` を最初に書くことになる。

```pascal
program F13;
function Next(N: Integer): Integer;
begin // E2001: function `Next` may return without assigning `Result`
  while True do
  begin
    if N > 10 then Exit(N);
    Inc(N);
  end;
end;
begin
  WriteLn(Next(1));
end.
```

## F-14 書きにくさ・低: 匿名メソッドの中で外側の `Result` に代入できない

`E0751: cannot capture Result`。理由と直し方がメッセージにあるので、すぐに直せる。

```pascal
program F14;
uses System.SysUtils;
function Count: Integer;
begin
  Result := 0;
  var Add: TProc := procedure begin Inc(Result) end; // E0751
  Add();
end;
begin
  WriteLn(Count);
end.
```

## F-15 性能・中: 動的配列への 1 要素ずつの追加が O(n) になる

`string` への `S := S + 'x'` は速い(10 万回で 2 ms)が、`A := A + [X]` は 10 万回で 13 秒かかった。
同じ書き方で 6000 倍違うので、気付かずに使うと遅い。

```pascal
program F15;
uses System.Diagnostics;
begin
  var Watch := TStopwatch.StartNew;
  var A: TArray<Integer> := nil;
  for var I := 1 to 20000 do A := A + [I];
  WriteLn(Length(A), ' items: ', Watch.ElapsedMilliseconds, ' ms');
end.
```

迂回: `TVec<T>` で倍々に広げる。

## F-16 不足・低: `--` より後の引数を `Puy.CommandLine` で区別できない

`--` は受け付けるが、位置引数がその前にあったか後にあったかは分からない。Git は
`git checkout main -- file` のように `--` でリビジョンとパスを分ける。

```pascal
program F16;
uses Puy.CommandLine;
type
  TOptions = record
    [Positional] Names: TArray<string>;
  end;
begin
  WriteLn(Length(TCommandLine.Parse<TOptions>(['a', '--', 'b']).Names)); // 2: 境目は分からない
end.
```

迂回: Git の書き方に合わせた `TArgs`(`src/Pit/Output.pas`)を書いた。

## F-17 不具合・高: 動的配列の `Delete` と `Insert` に変数の位置や個数を渡すと、別の値が使われる

位置か個数がローカル変数や引数のとき、間違った要素を消す、何も消さない、または範囲外の例外になる。
警告もエラーもなく配列の中身が壊れる。定数や式(`At + 0`)なら正しい。

```pascal
program F17;
procedure Remove(At, Count: Integer);
begin
  var L: TArray<Integer> := [10, 11, 12, 13];
  Delete(L, 1, Count);
  for var X in L do Write(X, ' '); // 期待: 10 12 13   実際: 10 11 12 13
  WriteLn;
  L := [10, 11, 12, 13];
  Delete(L, At, 1); // 期待: 10 12 13   実際: ERangeError (array index 13 is out of range 0..3)
end;
begin
  Remove(1, 1);
end.
```

`puy check --dump ir` には引数を連続したレジスターへ移す `Move t10, t7` があるが、
`--dump bytecode` では `ArrDelete r7` の前の `r8` と `r9` への `Move` が消えている。命令が後続の
レジスターを読むことを、不要な `Move` を消す処理が知らないように見える(`crates/puy-core/src/codegen/`)。
`Insert(X, L, At)` にも同じ症状がある。文字列の `Delete` / `Insert`、`Exchange` は正しい。

迂回: `Copy(L, 0, At) + Copy(L, At + Count, Length(L))` と書く。`pit` では配列の `Delete` と `Insert` を
使わない。

## F-18 不足・中: CRC-32 を計算する公開の関数がない

パックの索引には圧縮済みデータの CRC-32 が要る。標準ライブラリは `System.ZLib` と `System.Zip` の内部で
Rust の実装を使っているが、外には出していない。Pascal で表を引くと約 45 ns/バイトで、
10 MB に 0.5 秒かかる。

```pascal
program F18;
uses System.Hash;
begin
  WriteLn(THashCRC32.GetHashValue('abc')); // E0700: undeclared identifier `THashCRC32`
end.
```

迂回: 大きなデータは無圧縮の gzip ストリームを作り、末尾に書かれた CRC-32 を読む(約 4 ns/バイト)。
小さなデータは表を引く(`src/Pit/PackWriter.pas`)。

## F-19 書きにくさ・低: `Exchange` は配列と 2 つの添字だけを取り、2 つの変数の交換には使えない

`Exchange(A[I], A[J])` や `Exchange(X, Y)` と書くと「引数は 3 つ」とだけ言われ、正しい形が示されない。

```pascal
program F19;
var X, Y: Integer;
begin
  X := 1;
  Y := 2;
  Exchange(X, Y); // E0705: wrong number of arguments: expected 3, found 2
end.
```

## F-20 不足・低: 小さな定番の関数がない

配列に値があるかを調べる `TArray.Contains<T>` と、失敗時の値を渡せる `StrToInt64Def` がない。
Delphi にはあるので、つい書いてコンパイルエラーになる。

```pascal
program F20;
uses System.SysUtils, System.Generics.Collections;
begin
  var A: TArray<string> := ['x', 'y'];
  WriteLn(TArray.Contains<string>(A, 'x')); // E0700: `TArray` has no member `Contains`
  WriteLn(StrToInt64Def('12', 0)); // E0700: undeclared identifier `StrToInt64Def`
end.
```

迂回: ループを書く。数値は `Int64.TryParse` を使う。

## F-21 性能・中: 圧縮データの終わりの位置が要ると、小さな展開が遅いまま(0.4.0)

`ZDecompress` は 0.4.0 で速くなったが、どこまで読んだかを返さない。索引のないパックを先頭から読むには
終わりの位置が要るので、1 回 20 µs 以上かかる `TZDecompressionStream` を使うしかない。

```pascal
program F21;
uses System.Classes, System.Diagnostics, System.SysUtils, System.ZLib;
begin
  var Plain: TBytes;
  SetLength(Plain, 300);
  for var I := 0 to 299 do Plain[I] := I * 7 and 255;
  var Packed_: TBytes;
  ZCompress(Plain, Packed_);
  var Watch := TStopwatch.StartNew;
  for var I := 1 to 10000 do ZDecompress(Packed_, Plain);
  WriteLn('ZDecompress: ', Watch.ElapsedMilliseconds / 10:0:1, ' us');
  Watch := TStopwatch.StartNew;
  for var I := 1 to 10000 do
  begin
    SetLength(Plain, 301);
    TZDecompressionStream.Create(TBytesStream.Create(Packed_)).Read(Plain, 0, 301);
  end;
  WriteLn('TZDecompressionStream: ', Watch.ElapsedMilliseconds / 10:0:1, ' us');
end.
```

迂回: 位置が要らない読み方(索引のあるパック)では `ZDecompress` を使う。`index-pack` と `fsck` はストリームのまま。
