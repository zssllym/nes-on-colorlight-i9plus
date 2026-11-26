# openocd（上游 master）：给 CH347F 探针做 Xilinx 7 系列下载的兜底方案
#
# 为什么不用 nixpkgs 的 openocd 0.12.0：CH347 适配器驱动
# （src/jtag/drivers/ch347.c + tcl/interface/ch347.cfg）是 0.12.0 之后才合入
# 上游的，而 openFPGALoader 在这块 CH347F 上读不到 IDCODE（TDO 恒为 1）。
# 上游 openocd 的 ch347 驱动与 WCH 官方工具是同一套协议实现，所以这里直接
# 复用 nixpkgs 的 openocd 构建参数、只换源码并加上 --enable-ch347。
{
  openocd,
  autoreconfHook,
  lib,
  fetchFromGitHub,
}:
openocd.overrideAttrs (final: old: {
  pname = "openocd-ch347";
  version = "0.12.0-unstable-2026-11-24";

  src = fetchFromGitHub {
    owner = "openocd-org";
    repo = "openocd";
    rev = "cfd5d19f762d75ca1c0e6b6605f5e4f17ca4e9e4";
    hash = "sha256-ralgKr1Tz8+dmm/hqfuPZy073y7oBC5rrFxy8/V8/sE=";
  };

  nativeBuildInputs = (old.nativeBuildInputs or [ ]) ++ [ autoreconfHook ];

  configureFlags = (old.configureFlags or [ ]) ++ [ "--enable-ch347" ];

  meta = old.meta // {
    description = "OpenOCD with upstream CH347 JTAG adapter support";
    homepage = "https://github.com/openocd-org/openocd";
  };
})
