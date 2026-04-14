package main

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"

	"github.com/alecthomas/kong"
	"github.com/miekg/king"
	"github.com/sirkon/errors"
)

// CommandCompletion для реализации команды completion.
type CommandCompletion struct {
	Shell shellType `arg:"" required:"" help:"Shell to generate scripts for (zsh, bash and fish supported)."`
}

// Run запуск команды.
func (c CommandCompletion) Run(ctx *RunContext) error {
	parser, _ := kong.New(&Commands{})

	var completer king.Completer
	var dst string
	switch c.Shell {
	case shellTypeZsh:
		completer = &king.Zsh{}
		dst = "~/.zsh/completions/"
	case shellTypeBash:
		completer = &king.Bash{}
		dst = "~/.local/share/bash-completion/completions/"
	case shellTypeFish:
		completer = &king.Fish{}
		dst = "~/.config/fish/completions/"
	}

	completer.Completion(parser.Model.Node, appName)
	fmt.Println("generated script:")
	if _, err := os.Stdout.Write(completer.Out()); err != nil {
		return errors.Wrap(err, "dump written completion script")
	}

	home, err := os.UserHomeDir()
	if err != nil {
		return errors.Wrap(err, "get user home dir")
	}

	dst = strings.Replace(dst, "~/", home+"/", 1)

	if err := os.MkdirAll(dst, 0755); err != nil {
		return errors.Wrap(err, "create directory for user shell completions")
	}

	completionScriptName := filepath.Join(dst, "_"+appName)
	if err := os.WriteFile(completionScriptName, completer.Out(), 0644); err != nil {
		return errors.Wrap(err, "write completion script")
	}

	fmt.Printf(
		"Saved it in %s. Restart your %s or reload your .%s.rc.\n",
		strings.Replace(completionScriptName, home, "~", -1),
		c.Shell,
		c.Shell,
	)

	return nil
}

type shellType int

// UnmarshalText для реализации TextUnmarshaler.
func (s *shellType) UnmarshalText(text []byte) error {
	v := strings.ToLower(string(text))
	switch v {
	case "zsh":
		*s = shellTypeZsh
	case "bash":
		*s = shellTypeBash
	case "fish":
		*s = shellTypeFish
	default:
		return fmt.Errorf("shell type %q is not supported, use zsh, bash or fish", v)
	}

	return nil
}

const (
	shellTypeZsh shellType = iota
	shellTypeBash
	shellTypeFish
)

func (s shellType) String() string {
	switch s {
	case shellTypeZsh:
		return "zsh"
	case shellTypeBash:
		return "bash"
	case shellTypeFish:
		return "fish"
	default:
		return "unsupported"
	}
}
