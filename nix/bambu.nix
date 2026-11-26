# Bambu（PandA HLS）：C/C++ 高层次综合
#
# 上游提供预编译 AppImage（https://release.bambuhls.eu/），这里用 nixpkgs 的
# appimageTools 解包并包一层 FHS 环境运行 —— **不需要本地编译 LLVM/GCC 插件**。
# （自己从源码编 Bambu 要 GCC≥13 + clang 插件 + 一堆 vendor 依赖，代价很大。）
#
# 用法见 Makefile 的 BAMBU_C 变量和 rtl/c/ 下的例子。
#
# 上游：https://github.com/ferrandi/PandA-bambu （Apache-2.0 WITH LLVM-exception）
{
  lib,
  appimageTools,
  fetchurl,
}:

let
  pname = "bambu";
  version = "2026.11";

  src = fetchurl {
    url = "https://release.bambuhls.eu/bambu-${version}.AppImage";
    hash = "sha256-bozXBJwJ70jsfqLs6I6R8scL9nVHx3pxtv9ExOAI+gY=";
  };
in
appimageTools.wrapType2 {
  inherit pname version src;

  # Bambu 自己会调 clang 生成 LLVM IR；AppImage 里带了 compilers/clang-*
  # 这些库是它在某些后端/优化路径上会用到的
  extraPkgs = pkgs: with pkgs; [
    zlib
    libxml2
    gmp
    mpfr
    boost
    glib
    libffi
  ];

  meta = {
    description = "Bambu: high-level synthesis from C/C++ (prebuilt AppImage)";
    homepage = "https://github.com/ferrandi/PandA-bambu";
    license = lib.licenses.asl20;
    platforms = [ "x86_64-linux" ];
    mainProgram = "bambu";
  };
}
