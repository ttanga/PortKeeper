package main

import "syscall"

const (
	terminalGet = syscall.TIOCGETA
	terminalSet = syscall.TIOCSETA
)
