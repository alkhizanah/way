package main

import "core:fmt"
import "core:os"
import "core:strings"

import "llvm"

main :: proc() {
	program := os.args[0]

	if len(os.args) < 2 {
		fmt.eprintln("error: no command is provided")
		os.exit(1)
	}

	command := os.args[1]

	switch command {
	case "compile":
		input_file_path := ""
		output_llvm := false
		link_libraries := make([dynamic]string)

		for i := 2; i < len(os.args); i += 1 {
			arg := os.args[i]

			if strings.starts_with(arg, "-") {
				switch arg {
				case "--output-llvm":
					output_llvm = true

				case "--link-library", "-l":
					if i + 1 < len(os.args) {
						i += 1
						append(&link_libraries, os.args[i])
					} else {
						fmt.eprintfln("error: no library name is provided for --link-library")
						os.exit(1)
					}

				case:
					fmt.eprintfln("error: unknown option: %s", arg)
					os.exit(1)
				}
			} else if input_file_path == "" {
				input_file_path = arg
			} else {
				fmt.eprintfln("error: extra argument: %s", arg)
				os.exit(1)
			}
		}

		if input_file_path == "" {
			fmt.eprintfln("error: no input file path is provided")
			os.exit(1)
		}

		parser: Parser

		if !parser_init(&parser, input_file_path) do os.exit(1)

		if !parse(&parser) do os.exit(1)

		sema: Sema

		sema_init(&sema, &parser.ast)

		if !analyze(&sema) do os.exit(1)

		delete_ast(parser.ast)

		llvm_backend: LLVM_Backend

		llvm_init(
			&llvm_backend,
			strings.clone_to_cstring(parser.lexer.position.file_path),
			&sema.ir,
		)

		llvm_start(&llvm_backend)

		output_file_path := input_file_path

		if strings.ends_with(output_file_path, ".way") {
			output_file_path = output_file_path[:len(output_file_path) - 4]
		} else {
			output_file_path = fmt.tprintf("%s.out", output_file_path)
		}

		llvm_commit(&llvm_backend, output_file_path, link_libraries[:])


		if output_llvm {
			llvm.PrintModuleToFile(llvm_backend.module, fmt.ctprintf("%s.ll", output_file_path), nil)
		}

	case:
		fmt.eprintfln("error: unhandled command: %v", command)
		os.exit(1)
	}
}
