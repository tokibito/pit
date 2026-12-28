# FRICTION

Puy で `pit` を書いていて見つけた不具合、不足している API、書きにくい点。F-01 〜 F-20 は 0.3.0、F-21 からは 0.4.0 で見つけた。
見つけた順に番号を振る。重要度順のまとめは `REPORT.md` にある。

- 種類: **不足**(API や機能がない) / **不具合**(仕様か挙動がおかしい) / **性能** / **書きにくさ**
- 影響: 高(外部コマンドや大きな迂回が必要) / 中(迂回できるが手間か損失がある) / 低
- 再現コードは `puy run ファイル` でそのまま動く。コンパイルエラーになるものは、その旨を書いた

## 0.4.0 での状態

F-01 〜 F-20 の再現コードをすべて 0.4.0 で動かして確かめた。本文は 0.3.0 のときの記述のまま残す。F-21 からはすべて 0.4.0 で残っている。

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

迂回: `ZDecompress` で展開し、内容の Adler-32 と一致する 4 バイトを探して終わりを決める(`src/Pit/Zlib.pas`)。見つからないときだけ
ストリームを使う。

## F-22 不足・中: 標準出力に溜めた内容が、子プロセスの出力や接続待ちより先に出ない

出力がファイルかパイプのとき、`WriteLn` や `TConsole.Output` に書いた内容は溜められる。出力を引き継いだ子プロセスを起動しても、
`TTcpListener.Accept` で待っても書き出されないので、順番が入れ替わるか、相手と互いに待ち続ける。`TConsole.Output` は `TStream` で
`Flush` がなく、`Flush(Output)` が効くことは `puy doc Puy.Console` に書かれていない。別々の作業で 4 回当たった。

```pascal
program F22;
uses Puy.Process;
begin
  WriteLn('parent');
  // Flush(Output); を入れると正しい順になる
  TCommand.Create('echo').Args(['child']).Stdout(TStdio.Inherit).Status;
end.
```

迂回: 子プロセスの起動と待ち受けの前に `Flush(Output)`(`src/Pit/Output.pas` の `FlushOutput`)。

## F-23 性能・中: プログラムが大きいと起動が遅い

約 14.8 MB の `pit`(うちプログラムは約 3 MB)は、`--version` だけで CPU を約 46 ms 使う。次の空のプログラムは約 1 ms、`git --version` も約 1 ms。
`PUY_PROFILE=1` で見ると `pit` のコードは 1 ms 以下なので、残りは起動時のプログラムの読み込み。関数を機械的に増やした
プログラムでも、時間は大きさに比例した。短い命令を何度も呼ぶ道具では、`status` などの小さな操作の時間の半分以上がこれになる。

```pascal
program F23;
begin
  WriteLn('hello');
end.
```

迂回: なし。

## F-24 性能・中: `TShared<TBytes>.Value` を引数に渡すと、配列全体が写される

`Shared.Value[5]` や `Length(Shared.Value)` は速いが、`const` の引数に渡すだけで 100 MB につき約 35 ms かかる。「共有」という名前からは
分からず、`puy doc` にも説明がない。

```pascal
program F24;
uses Puy.Isolates, System.Diagnostics, System.SysUtils;

function First(const Data: TBytes): Integer;
begin
  Result := Data[0];
end;

begin
  var Data: TBytes;
  SetLength(Data, 100000000);
  var Shared := TShared<TBytes>.Create(Data);
  var Numbers: TArray<Integer> := [1, 2, 3, 4, 5, 6, 7, 8];
  for var IsArgument := False to True do
  begin
    var Watch := TStopwatch.StartNew;
    TParallel.Map<Integer, Integer>(
      Numbers,
      function(const N: Integer): Integer
      begin
        if IsArgument then
          Result := First(Shared.Value) // 200 〜 300 ms
        else
          Result := Shared.Value[0]; // 1 ms 未満
      end
    );
    WriteLn(IsArgument, ': ', Watch.ElapsedMilliseconds, ' ms');
  end;
end.
```

迂回: 渡さずに `Shared.Value[I]` と書くか、isolate の中で 1 回だけ取り出す。

## F-25 性能・低: `Puy.Bytes` の `ReadUInt64` が、1 バイトずつ読む自作の関数より遅い

リリースビルドで約 3 倍。まとめて変換する `BytesToCardinals` は十分に速い。

```pascal
program F25;
uses Puy.Bytes, System.Diagnostics, System.SysUtils;

function Read64(const B: TBytes; At: Integer): UInt64;
begin
  Result := UInt64(B[At]) shl 56 or UInt64(B[At + 1]) shl 48 or UInt64(B[At + 2]) shl 40 or
      UInt64(B[At + 3]) shl 32 or UInt64(B[At + 4]) shl 24 or UInt64(B[At + 5]) shl 16 or
      UInt64(B[At + 6]) shl 8 or UInt64(B[At + 7]);
end;

begin
  var Data: TBytes;
  SetLength(Data, 1000);
  var Sum: UInt64 := 0;
  var Watch := TStopwatch.StartNew;
  for var I := 1 to 1000000 do
    Sum := Sum xor Read64(Data, I and 511);
  WriteLn('own:        ', Watch.ElapsedMilliseconds, ' ns');
  Watch := TStopwatch.StartNew;
  for var I := 1 to 1000000 do
    Sum := Sum xor ReadUInt64(Data, I and 511, TByteOrder.BigEndian);
  WriteLn('ReadUInt64: ', Watch.ElapsedMilliseconds, ' ns');
end.
```

迂回: 自作の関数(`src/Pit/Base.pas` の `BE64`)を使い続けた。

## F-26 書きにくさ・中: 1 文字の文字列で始めた変数が `Char` になる

最初の値がたまたま 1 文字のときだけ起きるので気付きにくい。区切りや印を扱うコードで何度も当たった。メッセージは「`: string` を付ける」と
教えない。

```pascal
program F26;
uses System.SysUtils;
begin
  var Mark := '!';
  Mark := '';                    // E0702: expected `Char`, found `string`
  Mark := LowerCase('M');        // 同じ
  WriteLn('-'.PadLeft(7));       // E0700: `Char` has no member `PadLeft`
end.
```

迂回: `var Mark: string := '!'`。

## F-27 書きにくさ・中: ループの中の動的配列が前の回の中身を持ち越し、検査にも掛からない

代入前の読み取りは E2000 で止まるのに、`SetLength` は代入とみなされて通る。固定長の配列なら同じ書き方が E2000 になる。

```pascal
program F27;
begin
  for var I := 1 to 3 do
  begin
    var Counts: TArray<Integer>;
    SetLength(Counts, 2);
    Inc(Counts[0]);
    WriteLn(Counts[0]);          // 1, 2, 3
  end;
end.
```

迂回: `:= []` で始める。

## F-28 書きにくさ・中: `A[F]` の `F` が `A` を伸ばすと、伸びる前の配列に添字が使われる

「あれば位置を返し、なければ加えて返す」関数を添字に書くと、範囲外の例外になる。コンパイラーは何も言わない。

```pascal
program F28;
var Items: TArray<Integer>;
function Grow: Integer;
begin
  Items := Items + [7];
  Result := High(Items);
end;
begin
  WriteLn(Items[Grow]); // ERangeError: array index 0 is out of range 0..-1
end.
```

迂回: `var At := Grow; Items[At]` と分ける。

## F-29 書きにくさ・中: 自分を呼ぶ匿名メソッドは解放されず、警告もない

参照が輪になる。ツリーをたどる処理で自然に書いてしまい、捕まえた変数がすべて残る。

```pascal
program F29;
uses System.SysUtils;
type
  TNoisy = class(TRefObject)
    destructor Destroy; override;
  end;

destructor TNoisy.Destroy;
begin
  WriteLn('freed');
  inherited Destroy;
end;

procedure Leaks;
begin
  var Noisy := TNoisy.Create;
  var Count: TFunc<Integer, Integer> := nil;
  Count :=
      function(N: Integer): Integer
      begin
        Result := 0;
        if (N > 0) and (Noisy <> nil) then
          Result := 1 + Count(N - 1);
      end;
  WriteLn(Count(3));
end;

begin
  Leaks;
  WriteLn('after the call'); // `freed` は出ない
end.
```

迂回: 最後に `Count := nil` と書くか、クラスのメソッドにする。

## F-30 書きにくさ・中: 実装部どうしで使い合うユニットもエラーになる(E2505)

Delphi では、実装部の `uses` でなら 2 つのユニットが互いを使える。2 つのファイルで再現する。

```pascal
// A.pas
unit A;
interface
function One: Integer;
implementation
uses B;
function One: Integer;
begin
  Result := 1;
end;
end.
// B.pas
unit B;
interface
function Two: Integer;
implementation
uses A; // E2505: units `A` and `B` depend on each other
function Two: Integer;
begin
  Result := One + 1;
end;
end.
```

迂回: 共通の部分を別のユニットに分ける。関数を入れる変数で渡した所もある。

## F-31 不足・中: 正規表現に後方参照と先読み・後読みがない

Delphi(PCRE)にはある。実行時に例外になり、理由はメッセージに書いてある。

```pascal
program F31;
uses System.RegularExpressions, System.SysUtils;
begin
  try
    WriteLn(TRegEx.IsMatch('aa', '(.)\1'));
  except
    on E: Exception do WriteLn(E.Message); // backreferences are not supported
  end;
  try
    WriteLn(TRegEx.IsMatch('ab', 'a(?=b)'));
  except
    on E: Exception do WriteLn(E.Message); // look-around ... is not supported
  end;
end.
```

迂回: `grep -P` と基本正規表現の `\1` のために照合器を自作した(約 400 行)。

## F-32 書きにくさ・中: `roMultiLine` にすると `\r` も行の終わりになる

LF だけを区切りにしたいときに結果が変わる。`(?m-R)` で避けられることは `puy doc System.RegularExpressions` に書かれていない。

```pascal
program F32;
uses System.RegularExpressions;
begin
  WriteLn(TRegEx.Create('a$', [TRegExOption.roMultiLine]).IsMatch('a'#13#10'b')); // TRUE
  WriteLn(TRegEx.Create('(?m-R)a$', []).IsMatch('a'#13#10'b'));                   // FALSE
end.
```

迂回: `(?m-R)` を式の前に付ける。

## F-33 書きにくさ・低: 文字列の終わりの位置から `TRegEx.Match` を始められない

空の文字列に `Match(S, 1)` を呼んでも例外になる。

```pascal
program F33;
uses System.RegularExpressions, System.SysUtils;
begin
  try
    WriteLn(TRegEx.Create('$', []).Match('ab', 3).Success);
  except
    on E: Exception do WriteLn(E.Message); // start position 3 is out of the bounds ...
  end;
end.
```

迂回: 続きを探すループで毎回長さを確かめる。

## F-34 不足・中: 日本語などの古い文字コードがない

`TEncoding.GetEncoding` は UTF-8、UTF-16、ASCII、Latin-1 だけ。`working-tree-encoding` と、古いメールのパッチで要る。

```pascal
program F34;
uses System.SysUtils;
begin
  for var Page in [932, 50220, 51932, 1252, 28605] do
    try
      TEncoding.GetEncoding(Page);
    except
      on Ex: Exception do
        WriteLn(Ex.Message);     // code page 932 is not supported ほか、5 つとも
    end;
end.
```

迂回: Shift_JIS と EUC-JP の表(26 KB)と変換を自作した。ISO-2022-JP のメールには対応していない。

## F-35 不足・中: 標準入力以外の端末をエコーなしで読めない

`TConsole.WithRawMode` は標準入力だけ。認証情報のヘルパーのように標準入力がパイプのプログラムは、`/dev/tty` を開いて読めてもエコーを
止められない。端末で `echo x | puy run f35.pas` とすると分かる。

```pascal
program F35;
uses Puy.Console, System.IOUtils, System.SysUtils;
begin
  WriteLn('stderr is a terminal: ', TConsole.IsTerminal(TStandardStream.Error)); // TRUE
  try
    TConsole.WithRawMode(procedure begin WriteLn('raw'); end);
  except
    on E: Exception do
      WriteLn(E.ClassName, ': ', E.Message); // ENotSupportedException: standard input is not a terminal
  end;
  WriteLn('/dev/tty can be read: ', TFile.OpenRead('/dev/tty') <> nil); // TRUE
end.
```

迂回: なし。標準入力が端末のときだけパスワードを聞く。

## F-36 書きにくさ・低: 端末の大きさが分からないと `TConsole.Size` が例外になる

`IsTerminal(Output)` が真でも、大きさが 0 の端末では `ENotSupportedException`。

```pascal
program F36;
uses Puy.Console, System.SysUtils;
begin
  // 端末でない所で実行すると分かる
  try
    WriteLn(TConsole.Size.Columns);
  except
    on E: Exception do WriteLn(E.ClassName); // ENotSupportedException
  end;
end.
```

迂回: `try..except` で囲んで既定値にする。

## F-37 不足・低: 子プロセスの標準出力を、自分の標準エラー出力へ直接つなげない

`TStdio.ToStdout`(`2>&1`)はあるが、逆の `1>&2` がない。フックの出力で要る。

```pascal
program F37;
uses Puy.Process;
begin
  TCommand.Create('sh').Args(['-c', 'echo x']).Stdout(TStdio.ToStderr).Status; // E0700
end.
```

迂回: パイプで受けて書き直す。2 つの出力の行の順が入れ替わりうる。

## F-38 不足・低: `#!` のないスクリプトを起動できない

シェルや `execvp` はシェルで動かすが、`TCommand` は `Exec format error` になる。フックでは普通に使われる。

```pascal
program F38;
uses Puy.Process, System.IOUtils, System.SysUtils;
begin
  TFile.WriteAllText('k.sh', 'echo ran'#10);
  TFile.SetPermissions('k.sh', [TFilePermission.fpOwnerRead, TFilePermission.fpOwnerExecute]);
  try
    WriteLn(TCommand.Create('./k.sh').Status.Code);
  except
    on E: Exception do WriteLn(E.Message); // cannot start `./k.sh`: Exec format error (os error 8)
  end;
  TFile.Delete('k.sh');
end.
```

迂回: 先頭を読み、`#!` がなければシェルに渡す。

## F-39 書きにくさ・低: 配列の定数を `TArray<T>` に渡せない

`array of string` の引数や `for..in` なら使える。

```pascal
program F39;
const Words: array[0..1] of string = ('a', 'b');
function First(const Items: TArray<string>): string;
begin
  Result := Items[0];
end;
begin
  WriteLn(First(Words)); // E0702
end.
```

迂回: 一覧を返す関数か、型を付けた変数にする。

## F-40 書きにくさ・低: `Min` に `Int64` と定数を渡せない

定数が `Integer` にも `Int64` にもなるため。

```pascal
program F40;
uses System.Math;
const
  Limit = 1024;
begin
  var Size: Int64 := 5;
  WriteLn(Min(Size, Limit)); // E0734: ambiguous call to overloaded `Min`
end.
```

迂回: `Int64(Limit)`。

## F-41 書きにくさ・低: `Assert.IsFalse(...)` のエラーが原因を教えない

DUnitX のつもりで書くと、`Assert` が手続きであることではなく、型ヘルパーの話になる。

```pascal
program F41;
begin
  Assert.IsFalse(1 > 2);
  // error[E3200]: type helpers for built-in types are not supported yet
end.
```

迂回: `Assert(not ...)`。

## F-42 書きにくさ・低: 範囲の外の変数と同じ名前の列挙値があると、誤った直し方を勧める

本来は「宣言されていない」だが、同名の列挙値で直すように言い、`puy fix` もそう直す。

```pascal
program F42;
type TKind = (Commit, Tree);
begin
  begin
    var Commit := 5;
    WriteLn(Commit);
  end;
  WriteLn(Commit); // E0736: replace with `TKind.Commit`
end.
```

迂回: メッセージを疑う。

## F-43 書きにくさ・低: 実行中のプログラムに上書きビルドできない

`error[E2515]: cannot write ...: Text file busy`。別名で書いて置き換えれば、Linux と macOS では起きない。

```pascal
program F43; // puy build の後で実行し、その間にもう一度 puy build する
uses System.SysUtils;
begin
  Sleep(3000);
end.
```

迂回: 終わるのを待つか、`-o` で別の名前にする。

## F-44 不足・低: `THashSet<T>.AddRange`、`TArray.Reverse<T>`、`FormatFloat` がない

```pascal
program F44;
uses System.Generics.Collections, System.SysUtils;
begin
  var S := THashSet<Integer>.Create;
  S.AddRange([1, 2]); // E0700
  S.Free;
  var Items: TArray<Integer> := [1, 2, 3];
  TArray.Reverse<Integer>(Items); // E0700
  WriteLn(FormatFloat('0.00', 1.5)); // E0700
end.
```

迂回: ループと `Format('%.2f', [1.5])`。
