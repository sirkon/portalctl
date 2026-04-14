package main

import (
	"strings"
	"testing"
)

func TestShowBashComplete(t *testing.T) {
	t.Log("\n" + strings.Join(bashRCAppend("pj"), "\n"))
}
