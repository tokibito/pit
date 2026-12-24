unit Pit.Oid_test;

interface

implementation

uses
  Pit.Base,
  Pit.Oid,
  Puy.Testing;

[Test]
procedure RoundTrips;
begin
  var Id := TOid.Parse(EmptyTreeHex);
  Assert(Id.ToHex = EmptyTreeHex);
  var Bytes := TByteBuilder.Create;
  Id.AppendTo(Bytes);
  Assert(Bytes.Size = 20);
  Assert(TOid.FromBytes(Bytes.ToBytes, 0) = Id);
  Assert(BytesToHex(Bytes.ToBytes) = EmptyTreeHex);
  Assert(
    TOid.Parse('ffffffffffffffffffffffffffffffffffffffff').ToHex =
        'ffffffffffffffffffffffffffffffffffffffff'
  );
end;

[Test]
procedure Compares;
begin
  var Low := TOid.Parse('00000000000000000000000000000000000000ff');
  var High := TOid.Parse('8000000000000000000000000000000000000000');
  Assert(Low < High);
  Assert(not (High < Low));
  Assert(Low <> High);
  Assert(TOid.Zero.IsZero);
end;

[Test]
procedure RejectsBadNames;
begin
  var Id: TOid;
  Assert(not TOid.TryParse('4b82', Id));
  Assert(not TOid.TryParse('4b825dc642cb6eb9a060e54bf8d69288fbee490g', Id));
end;

[Test]
procedure QuotesPaths;
begin
  Assert(QuotePath('a b') = 'a b');
  Assert(QuotePath('a"b') = '"a\"b"');
  Assert(QuotePath('é') = '"\303\251"');
end;

end.
