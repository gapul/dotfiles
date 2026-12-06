{
  fetchurl,
  libime,
  runCommand,
}:

let
  source = fetchurl {
    url = "https://raw.githubusercontent.com/kanchoku/mozc-tcode-table/66364daea8a5b09c1e4f4047de2ab45c45edd8ec/roman.t-code.txt";
    hash = "sha256-o0VoCOiVmdsRUb3HeFJiLKIF7SuGtE2JXGJ6YyNNnVk=";
  };
in
runCommand "fcitx5-tcode-table" { nativeBuildInputs = [ libime ]; } ''
  mkdir -p "$out/share/fcitx5/inputmethod" "$out/share/libime"
  {
    echo 'KeyCode=1234567890qwertyuiopasdfghjkl;zxcvbnm,./'
    echo 'Length=2'
    echo '[Data]'
    tr '\t' ' ' < ${source}
  } > tcode.txt
  libime_tabledict tcode.txt "$out/share/libime/tcode.main.dict"

  cat > "$out/share/fcitx5/inputmethod/tcode.conf" <<EOF
  [InputMethod]
  Name=T-Code
  Label=漢
  LangCode=ja
  Addon=table
  Configurable=True

  [Table]
  File=$out/share/libime/tcode.main.dict
  AutoSelect=True
  AutoSelectLength=2
  PageSize=0
  UseSystemLanguageModel=False
  UseContextRelatedOrder=False
  EOF
''
