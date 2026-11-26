# Google XLS（Accelerated HW Synthesis）：DSLX → XLS IR → Verilog 的高层综合
#
# 上游直接发 Linux x64 预编译包（含 codegen_main / ir_converter_main / opt_main
# / interpreter_main / dslx_fmt 以及 DSLX 标准库），所以这里只是取二进制、打 RPATH，
# **不需要本地编译**（自己用 Bazel 编 XLS 要几十 GB 磁盘和很久）。
#
# 用法见 rtl/xls/ 下的例子和 Makefile 的 XLS_DSLX 变量。
#
# 上游：https://github.com/google/xls （Apache-2.0）
{
  lib,
  stdenv,
  fetchurl,
  autoPatchelfHook,
}:

stdenv.mkDerivation (finalAttrs: {
  pname = "xls";
  version = "0.0.0-11258-ge27ef1ee5";

  src = fetchurl {
    url = "https://github.com/google/xls/releases/download/v${finalAttrs.version}/xls-v${finalAttrs.version}-linux-x64.tar.gz";
    hash = "sha256-R+kmXHFInrBaX0r+Vkik5fy+JeI396Y3fFAUYzmjGy4=";
  };

  nativeBuildInputs = [ autoPatchelfHook ];
  buildInputs = [ stdenv.cc.cc.lib ];

  unpackPhase = ''
    runHook preUnpack
    tar xzf "$src" --strip-components=1
    runHook postUnpack
  '';

  installPhase = ''
    runHook preInstall
    mkdir -p $out/bin
    for b in codegen_main ir_converter_main opt_main interpreter_main \
             parse_and_typecheck_dslx_main dslx_fmt print_bom; do
      install -Dm755 "$b" "$out/bin/$b"
    done
    # DSLX 标准库：import std; 之类需要
    mkdir -p $out/share
    cp -r xls "$out/share/"
    install -Dm644 LICENSE THIRD_PARTY_NOTICES.txt -t "$out/share/doc/xls"
    runHook postInstall
  '';

  # DSLX 的 import 路径由这个变量给出（xls/dslx/stdlib 的上一级）
  passthru.dslxStdlib = "$out/share";

  meta = {
    description = "XLS: accelerated HW synthesis (DSLX to Verilog), prebuilt upstream binaries";
    homepage = "https://github.com/google/xls";
    license = lib.licenses.asl20;
    platforms = [ "x86_64-linux" ];
    mainProgram = "codegen_main";
  };
})
