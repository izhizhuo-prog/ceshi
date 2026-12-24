#!/bin/bash
# 一键编译脚本：自动安装 Theos 并编译出可注入 simNote 的 dylib
# 用法：在 Mac 或 Linux(WSL) 终端里运行  bash build.sh
# 说明：Windows 本身不能编译 iOS dylib，需要 Mac 或 WSL Ubuntu

set -e
cd "$(dirname "$0")"

echo "=========================================="
echo "  simNote 自动化 dylib 一键编译"
echo "=========================================="

# 1) 检测系统
OS="$(uname -s)"
echo "当前系统: $OS"

if [ "$OS" = "Darwin" ]; then
    if ! xcode-select -p >/dev/null 2>&1; then
        echo "正在安装 Xcode 命令行工具..."
        xcode-select --install || true
        echo "请在弹窗里点『安装』，装完后重新运行本脚本。"
        exit 1
    fi
    export THEOS="${THEOS:-$HOME/theos}"
elif [ "$OS" = "Linux" ]; then
    echo "检查 Linux 编译依赖..."
    missing=""
    for c in git curl clang ldid dpkg; do
        command -v $c >/dev/null 2>&1 || missing="$missing $c"
    done
    if [ -n "$missing" ]; then
        echo "缺少依赖:$missing"
        echo "请先执行: sudo apt update && sudo apt install -y git curl clang ldid dpkg"
        exit 1
    fi
    export THEOS="${THEOS:-$HOME/theos}"
else
    echo "不支持的系统 $OS。请在 Mac 或 WSL Ubuntu 里运行。"
    exit 1
fi

# 2) 安装 Theos
if [ ! -d "$THEOS/include" ]; then
    echo "正在安装 Theos 到 $THEOS ..."
    git clone --recursive https://github.com/theos/theos.git "$THEOS"
fi

# 3) 编译（用 make 直接出 dylib，Mac 上不依赖 dpkg）
echo "开始编译..."
export PATH="$THEOS/bin:$PATH"
make clean || true
make

# 4) 收集 dylib 到 output 目录
mkdir -p output
DYLIB=$(find .theos -name "simnote_automation.dylib" | head -n 1)
if [ -n "$DYLIB" ]; then
    cp "$DYLIB" output/
    echo ""
    echo "=========================================="
    echo "  编译成功！"
    echo "  要注入的文件: output/simnote_automation.dylib"
    echo "  把这个文件传到手机，用 TrollFools 注入 simNote"
    echo "=========================================="
else
    echo "编译可能失败，请检查上方报错信息。"
    exit 1
fi
