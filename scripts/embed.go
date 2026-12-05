package scripts

import _ "embed"

// InstallSH 与 InstallPS1 嵌入安装脚本，供服务端直接下发（适配无外网/内网部署场景）。
//
//go:embed install.sh
var InstallSH []byte

//go:embed install.ps1
var InstallPS1 []byte
