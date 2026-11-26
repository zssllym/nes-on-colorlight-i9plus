# sv2v：SystemVerilog → Verilog-2005 转换器（zachjs/sv2v）
#
# 用途：把 yosys `-sv` 前端吃不下的 SystemVerilog（package、struct/union、
# interface、enum、generate 里的一些写法……）先降级成 Verilog-2005，再交给
# yosys 综合。它比 slang/sv-elab 轻得多，而且**上游直接发 Linux 预编译二进制**，
# 所以这里只是取二进制、打一下 RPATH，不需要本地编译。
#
# 流程：sv2v foo.sv > foo.v && yosys read_verilog foo.v ...
#
# 上游：https://github.com/zachjs/sv2v （BSD-3-Clause，见 $out/share/doc/sv2v）
{
  lib,
  stdenv,
  fetchurl,
  unzip,
  autoPatchelfHook,
  gmp,
}:

stdenv.mkDerivation (finalAttrs: {
  pname = "sv2v";
  version = "0.0.13";

  src = fetchurl {
    url = "https://github.com/zachjs/sv2v/releases/download/v${finalAttrs.version}/sv2v-Linux.zip";
    hash = "sha256-VSeZodds0Xe5tMxjo+d4I6PSputOwAZWkoir7/KOH/g=";
  };

  nativeBuildInputs = [
    unzip
    autoPatchelfHook
  ];

  buildInputs = [ gmp ];

  unpackPhase = ''
    runHook preUnpack
    unzip -q "$src"
    runHook postUnpack
  '';

  installPhase = ''
    runHook preInstall
    install -Dm755 sv2v-Linux/sv2v "$out/bin/sv2v"
    install -Dm644 sv2v-Linux/LICENSE sv2v-Linux/NOTICE \
      -t "$out/share/doc/sv2v"
    runHook postInstall
  '';

  meta = {
    description = "SystemVerilog to Verilog converter (prebuilt upstream binary)";
    homepage = "https://github.com/zachjs/sv2v";
    license = lib.licenses.bsd3;
    platforms = [ "x86_64-linux" ];
    mainProgram = "sv2v";
  };
})
