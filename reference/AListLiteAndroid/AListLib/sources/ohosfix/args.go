// Package ohosfix 必须被 main 包第一个导入。
//
// 背景：c-shared 形态下 Go 没有「程序名」，os.Args 是长度 0 的数组。
// 而 spf13/pflag 在包级 init 里访问 os.Args[0]，直接 panic：
//
//	panic: runtime error: index out of range [0] with length 0
//	github.com/spf13/pflag.init()
//
// Go 的包级 init 按导入顺序执行，所以只要本包排在 pflag 之前，就能把 os.Args
// 补成一个至少有一个元素的切片，让 pflag 的 init 正常通过。
package ohosfix

import "os"

func init() {
	if len(os.Args) == 0 {
		os.Args = []string{"openlist"}
	}
}
