{
  description = "Colorlight i9+ FPGA board (Xilinx Artix-7 XC7A50T-FGG484) — open-source development environment";

  # The toolchain is the openXC7 community project, which continues the
  # nextpnr-xilinx line and ships a Nix integration of its own:
  #
  #   yosys (synth_xilinx) -> nextpnr-xilinx -> fpga-as -> .bit
  #
  # plus the Project X-Ray database, the chip-database generator and
  # openFPGALoader.  We only add a simulation bench and the board defaults
  # on top of its devShell — no Vivado anywhere.
  inputs = {
    openxc7.url = "github:openXC7/toolchain-nix";
    nixpkgs.follows = "openxc7/nixpkgs";
  };

  outputs =
    { self, nixpkgs, openxc7 }:
    let
      systems = [
        "x86_64-linux"
        "aarch64-linux"
      ];
      forAllSystems = f: nixpkgs.lib.genAttrs systems (system: f system nixpkgs.legacyPackages.${system});

      # openFPGALoader <= 1.2.0 only knows the CH347T (1a86:55dd); the CH347F
      # (1a86:55de) that this board is programmed with needs `ch347f_jtag`,
      # which upstream only has on master.  Pin a master commit until a
      # release contains it.
      mkOpenfpgaloader =
        system: pkgs:
        pkgs.openfpgaloader.overrideAttrs (old: {
          version = "1.2.0-unstable-2026-11-24";
          src = pkgs.fetchFromGitHub {
            owner = "trabucayre";
            repo = "openFPGALoader";
            rev = "3c52ab1487ff759e1a3790346455ec7e92ba8c44";
            hash = "sha256-LaGxHzeO5/adpEoKIRXWsccIXz/ZKshuO/efJ/MBtaE=";
          };

        });

      # ---- board specifics ------------------------------------------------
      board = {
        part = "xc7a50tfgg484-1"; # -1 speed grade matters: timing tables are per grade
        dbPart = "xc7a50tfgg484"; # PART without the speed grade: names the chip db
        die = "xc7a50t"; # the chip db is generated per die
        family = "artix7";
        project = "blinky";
      };
    in
    {
      devShells = forAllSystems (
        system: pkgs:
        let
          oc = openxc7.packages.${system};
          lib = pkgs.lib;
          py = pkgs.python312Packages;
          # Amaranth（Python HDL）：单独的解释器，避免它的 python 抢走 PATH 里
          # 给 prjxray/fasm 用的 python3.12
          amaranthPy = pkgs.python3.withPackages (ps: [ ps.amaranth ]);
          sitePkgs = pkgs.python312.sitePackages;

          # fasm2frames (the legacy assembler) imports the prjxray and fasm
          # python packages; the latter needs Cython at runtime for pyximport.
          pythonPath = lib.concatStringsSep ":" (
            [ "${oc.prjxray}/usr/share/python3" ]
            ++ map (p: "${p}/${sitePkgs}") [
              oc.fasm
              py.textx
              py.arpeggio
              py.pyyaml
              py.simplejson
              py.intervaltree
              py.sortedcontainers
              py.cython
            ]
          );
        in
        {
          # nix develop
          #
          # Deliberately *not* openxc7.devShell wholesale: that one also pulls
          # sv-elab, which builds the whole slang SystemVerilog frontend.  The
          # tools below are the complete flow for plain Verilog designs; use
          # `nix develop github:openXC7/toolchain-nix` when you need SystemVerilog.
          default = pkgs.mkShell {
            packages =
              (with pkgs; [
                yosys
                python312
                gnumake
                git
                # simulation / waveform viewing
                iverilog
                verilator
                gtkwave
              ])
              ++ [
                oc.nextpnr
                oc.prjxray
                oc.fasm
                oc.fpga-assembler
                (mkOpenfpgaloader system pkgs)
                (pkgs.callPackage ./nix/openocd-ch347.nix { })
                (pkgs.callPackage ./nix/sv2v.nix { })
                (pkgs.callPackage ./nix/xls.nix { })
                (pkgs.callPackage ./nix/bambu.nix { })
                # slang 完整 SV 前端（yosys 插件 read_slang）；已在 store 里，进 shell 无额外成本
                oc.sv-elab
              ];

            # Consumed by the Makefile and by openXC7's own makefiles.
            NEXTPNR_XILINX_DIR = "${oc.nextpnr}";
            NEXTPNR_XILINX_PYTHON_DIR = "${oc.nextpnr}/share/nextpnr";
            PRJXRAY_DB_DIR = "${oc.nextpnr}/share/nextpnr/external/prjxray-db";
            PRJXRAY_PYTHON_DIR = "${oc.prjxray}/usr/share/python3";
            SV_ELAB_PLUGIN = "${oc.sv-elab}/slang.so";
            AMARANTH_PYTHON = "${amaranthPy}/bin/python3";
            XLS_DSLX_STDLIB = "${pkgs.callPackage ./nix/xls.nix { }}/share";
            PYTHONPATH = pythonPath;

            FPGA_PART = board.part;
            FPGA_FAMILY = board.family;
            FPGA_DIE = board.die;
            FPGA_DBPART = board.dbPart;

            shellHook = ''
              echo ""
              echo "  Colorlight i9+ · ${board.part} · openXC7 toolchain"
              echo "  yosys + nextpnr-xilinx + fpga-as + openFPGALoader, no Vivado"
              echo ""
              echo "  make                      build build/${board.project}.bit"
              echo "  make program CABLE=…      load into SRAM over JTAG (volatile)"
              echo "  make flash   CABLE=…      write the bitstream to SPI flash"
              echo "  make help                 all targets"
              echo ""
            '';
          };
        }
      );

      # `nix build .#bitstream` — the same flow as the Makefile, but as a pure
      # Nix derivation (no devshell needed).  Result: result/blinky.bit
      packages = forAllSystems (
        system: pkgs:
        let
          oc = openxc7.packages.${system};
          src = pkgs.lib.cleanSourceWith {
            src = ./.;
            filter =
              path: type:
              let
                base = baseNameOf (toString path);
              in
              !(builtins.elem base [
                "build"
                "result"
              ]) && !(pkgs.lib.hasPrefix "result-" base);
          };
        in
        rec {
          openfpgaloader = mkOpenfpgaloader system pkgs;

          # 上游 openocd（含 CH347 驱动），CH347F 下载的兜底方案
          openocd-ch347 = pkgs.callPackage ./nix/openocd-ch347.nix { };

          # sv2v：SystemVerilog -> Verilog 转换器（上游预编译二进制，不用本地编译）
          sv2v = pkgs.callPackage ./nix/sv2v.nix { };

          # Google XLS（DSLX 高层综合，上游预编译二进制）
          xls = pkgs.callPackage ./nix/xls.nix { };

          # Bambu（C/C++ 高层次综合，上游预编译 AppImage）
          bambu = pkgs.callPackage ./nix/bambu.nix { };

          # 完整 SystemVerilog 前端（povik/sv-elab，基于 slang）。
          # 默认 devshell 不带它：编译 slang 很久；普通可综合 SV 用 yosys -sv 就够。
          # 需要 interface / class / 动态数组等时：nix build .#sv-elab
          sv-elab = openxc7.packages.${system}.sv-elab;

          bitstream = pkgs.stdenvNoCC.mkDerivation {
            pname = "i9plus-${board.project}";
            version = "0.1.0";
            inherit src;

            nativeBuildInputs = [
              oc.nextpnr
              oc.fpga-assembler
              pkgs.yosys
              pkgs.python3
            ];

            dontConfigure = true;

            buildPhase = ''
              runHook preBuild
              export PRJXRAY_DB_DIR=${oc.nextpnr}/share/nextpnr/external/prjxray-db
              export NEXTPNR_XILINX_DIR=${oc.nextpnr}

              mkdir -p build/chipdb
              python3 $NEXTPNR_XILINX_DIR/share/nextpnr/himbaechel/uarch/xilinx/gen/xilinx_gen.py \
                --xray $PRJXRAY_DB_DIR/${board.family} \
                --device ${board.die} --bba build/chipdb/${board.die}.bba
              bbasm -l build/chipdb/${board.die}.bba build/chipdb/${board.dbPart}.bin

              yosys -p "synth_xilinx -flatten -abc9 -arch xc7 -top ${board.project}; write_json build/${board.project}.json" \
                rtl/${board.project}.v
              nextpnr-xilinx --chipdb build/chipdb/${board.dbPart}.bin \
                --xdc constr/blinky.xdc --json build/${board.project}.json \
                --fasm build/${board.project}.fasm
              fpga-as --prjxray_db_path=$PRJXRAY_DB_DIR/${board.family} \
                --part ${board.part} build/${board.project}.fasm > ${board.project}.bit
              runHook postBuild
            '';

            installPhase = ''
              runHook preInstall
              mkdir -p $out
              install -m644 ${board.project}.bit $out/
              runHook postInstall
            '';
          };

          default = bitstream;
        }
      );
    };
}
