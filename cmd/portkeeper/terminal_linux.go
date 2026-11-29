package main

import "syscall"

const (
	terminalGet = syscall.TCGETS
	terminalSet = syscall.TCSETS
)
