//go:build restart_it

package main

// cgo 不能出现在 _test.go 里，这里通过 main.go 中的 openListStartGo 绕开 *C.char。
func startForTest(dir string) int {
	return openListStartGo(dir)
}
