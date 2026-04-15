package main

import (
	"fmt"
	"go/ast"
	"go/parser"
	"os"
	"path/filepath"
	"strings"

	"github.com/alecthomas/kong"
	"github.com/miekg/king"
	"github.com/sirkon/errors"
)

// CommandCompletion для реализации команды completion.
type CommandCompletion struct {
	Shell  shellType      `arg:"" required:"" help:"Shell to generate scripts for (zsh, bash and fish supported)."`
	Jumper identifierName `short:"j" default:"pj" help:"Jumper function name to cd into portals."`
}

// Run запуск команды.
func (c CommandCompletion) Run(ctx *RunContext) error {
	p, _ := kong.New(&Commands{})

	var completer king.Completer
	var dst string
	var namer func(string) string
	var jumper func(string) map[string]string
	switch c.Shell {
	case shellTypeZsh:
		completer = &king.Zsh{}
		dst = "~/.zsh/"
		namer = zshName
		jumper = zshJumper
	case shellTypeBash:
		completer = &king.Bash{}
		dst = "~/.local/share/bash-completion/"
		namer = bashName
		jumper = bashJumper
	case shellTypeFish:
		completer = &king.Fish{}
		dst = "~/.config/fish/"
		namer = fishName
		jumper = fishJumper
	}

	completer.Completion(p.Model.Node, appName)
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

	completionScriptName := filepath.Join(dst, "completions", namer(appName))
	if err := os.WriteFile(completionScriptName, completer.Out(), 0644); err != nil {
		return errors.Wrap(err, "write completion script")
	}

	for k, v := range jumper(string(c.Jumper)) {
		if k == "" {
			fmt.Println()
			fmt.Printf("\033[0;31m# Put this into your .%src\033[0;32m\n", c.Shell)
			fmt.Println(v)
			fmt.Println("\033[0m")
			continue
		}

		jumperCompletionScriptName := filepath.Join(dst, k)
		if err := os.WriteFile(jumperCompletionScriptName, []byte(v), 0644); err != nil {
			return errors.Wrap(err, "write jumper completion script")
		}
	}

	fmt.Printf(
		"Saved it in %s. Restart your %s or reload your .%s.rc.\n",
		strings.Replace(completionScriptName, home, "~", -1),
		c.Shell,
		c.Shell,
	)

	return nil
}

func zshName(name string) string {
	return "_" + name
}

func bashName(name string) string {
	return name
}

func fishName(name string) string {
	return name + ".fish"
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

type identifierName string

// UnmarshalText для реализации encoding.TextUnmarshaler.
func (id *identifierName) UnmarshalText(text []byte) error {
	t := string(text)
	expr, err := parser.ParseExpr(t)
	if err != nil {
		return errors.New("invalid identifier")
	}

	_, ok := expr.(*ast.Ident)
	if !ok {
		return errors.New("invalid identifier")
	}

	(*id) = identifierName(t)
	return nil
}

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

func zshJumper(jumper string) map[string]string {
	return map[string]string{
		"": "autoload -Uz " + jumper,
		"functions/" + jumper: strings.Join([]string{
			jumper + "() {",
			"    cd \"`portalctl show $1`\"",
			"}",
		}, "\n"),
		"completions/" + "_" + jumper: strings.Join([]string{
			"#compdef pj",
			"compdef _" + jumper + " " + jumper,
			"",
			"_" + jumper + "() {",
			"    if [ ${#words[@]} -ge 3 ]; then",
			"	    return",
			"    fi",
			`    echo ${words} " | " ${#words[@]} >> ~/.pj`,
			"    local -a _values",
			"    tocomp=${words[2]}",
			`    _values=("${(@f)$(portalctl prefix $tocomp)}")`,
			"    compadd -a _values",
			"}",
			"",
		}, "\n"),
	}
}

func bashJumper(jumper string) map[string]string {
	return map[string]string{
		"": strings.Join([]string{
			jumper + "() {",
			"    cd \"`portalctl show $1`\"",
			"}",
		}, "\n"),
		"completions/" + jumper: strings.Join([]string{
			"complete_portal() {",
			"    COMPREPLY=($(compgen -W \"`portalctl prefix $2`\"))",
			"}",
			"complete -F complete_portal " + jumper,
		}, "\n"),
	}
}

func fishJumper(jumper string) map[string]string {
	return map[string]string{
		"functions/" + jumper + ".fish": strings.Join([]string{
			"function " + jumper,
			"    cd \"(portalctl show $argv[1])\"",
			"end",
		}, "\n"),
		"completions/" + jumper + ".fish": strings.Join([]string{
			`complete -c ` + jumper + ` -f -a "(portalctl prefix (commandline -ct) 2>/dev/null)"`,
		}, "\n"),
	}
}
