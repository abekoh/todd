#!/bin/sh
# Noteの表示に使うJavaScriptのライブラリを、Resources/note-view/vendor に入れ直す。
# 版を上げるときは、版とハッシュ(npmの dist.integrity)を書き換えて実行し、差分をコミットする。
set -eu
cd "$(dirname "$0")/.."

dest=Resources/note-view/vendor
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$dest"
: > "$tmp/LICENSES.txt"

# 取得してハッシュを確かめ、$tmp/<名前> に展開する。ライセンスは1つのファイルにまとめる。
fetch() {
    name=$1 version=$2 integrity=$3 folder="$tmp/$(basename "$1")"
    mkdir -p "$folder"
    curl -fsS "https://registry.npmjs.org/$name/-/$(basename "$name")-$version.tgz" -o "$folder.tgz"
    actual=$(openssl dgst -sha512 -binary "$folder.tgz" | openssl base64 -A)
    [ "$actual" = "$integrity" ] || { echo "Unexpected hash: $name $version ($actual)" >&2; exit 1; }
    tar xzf "$folder.tgz" -C "$folder" --strip-components 1
    {
        printf '%s\n' "======== $name $version ========" ''
        cat "$folder"/LICENSE*
        printf '\n\n'
    } >> "$tmp/LICENSES.txt"
}

fetch markdown-it 15.2.1 PCYTS+RkUhupN3irJZ6xM2abuE0cBdG+Ppyxf+UTOd6t5m4zCS+iBcy2tkOSPmSxcpYRR7VvdIKP1HIf23GbrQ==
fetch @highlightjs/cdn-assets 11.13.0 MLjGCvvXhQmBPuCFA0UWl7FGwL8mAsHASG6XJ2PdEq2ZGy/bVwEZRejnUIWzvfbtxUFR0ULNYU0jaw6pHjYJPg==
fetch mermaid 13.0.0 0Uk8PJOpT+swi1Pl+tuja0rpeBFNpC8KXNQwFqyBvggxR3ywmM6fA4JJDSJCTjFvPHSjlly7dsuedjHZR4GGIQ==
{
    printf '%s\n' '======== Third-party notices for mermaid ========' ''
    cat "$tmp/mermaid/THIRD_PARTY_NOTICES"
    printf '\n\n'
} >> "$tmp/LICENSES.txt"

# markdown-itのファイルに含まれるもの。ライセンスだけを使う。
fetch mdurl 2.1.0 1+HBaOx0zi/dQWht8rNv9MYf9qqpqL/kxI0hXImU6Y547zM6Sni8BQibt7ifgMcYtQg41ao3Ivd6cnSM86inpg==
fetch entities 8.1.0 kxL7msIffSuh9aaFAMD7rxAIuTRMAHMeBtgHW2yUdWw732ZNh4MehkF2gdjvtdmikkaIP9bFDDJOPlsvm7avrA==
fetch uc.micro 3.0.0 U3PppEkleoTnIfi8BozMx3yju3qc/L6SwqWo2Sw+54PX+PX0q9I+r1Um5HCmqD7n9VDX5/v3vQH/AjA6deDdtw==
fetch linkify-it 6.1.2 cSnsAHdN6l53Dnq8OWZhivjOtShE/c39QDt891RYmA8KLN9Wt8szHE63V8Z7b2tTADnFnp5/i/Y07DHRzEUnTQ==
fetch punycode.js 2.3.1 uxFIHU0YlHYhDQtV4R9J6a52SLx28BCjT+4ieh7IGbgwVJWO+km431c4yRlREUAsAmt/uMjQUyQHNEPf0M39CA==

# ソースマップは置かないので、その場所を示す行を除く。
sed '/^\/\/# sourceMappingURL=/d' "$tmp/markdown-it/dist/browser/markdown-it.umd.min.js" > "$dest/markdown-it.min.js"
cp "$tmp/cdn-assets/highlight.min.js" "$dest/highlight.min.js"
cp "$tmp/mermaid/dist/mermaid.min.js" "$dest/mermaid.min.js"
cp "$tmp/LICENSES.txt" "$dest/LICENSES.txt"
