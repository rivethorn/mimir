#+feature dynamic-literals
package command

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"

import "core:terminal/ansi"
import "pkgs:cli"
import "pkgs:reflags"
import "pkgs:util"

@(private = "file")
Build_Error :: enum {
	None,
	Command_Not_Found,
	No_Working_Dir,
	Compilation_Failure,
	Spawn_Failure,
}

@(private = "file")
Build_Config :: struct {
	name:            string,
	src_path:        string,
	output:          string,
	compiler_flags:  []string,
	release, silent: bool,
	// is_file builds a single file with `odin build -file`.
	is_file:         bool,
}


@(private = "file")
get_collections :: proc(
	cwd: string,
) -> (
	result: [dynamic]string,
	fail: ^reflags.Error,
) {
	config: Ols

	ols_path, _ := filepath.join({cwd, "ols.json"}, context.temp_allocator)

	// Outside a project there is no ols.json: build with no collections.
	if !os.exists(ols_path) {
		return make([dynamic]string, 0, 4, context.temp_allocator), nil
	}

	config_file, err := os.read_entire_file(ols_path, context.temp_allocator)
	if err != nil {
		return nil, reflags.command_fail(
			"mimir build",
			fmt.tprintf("Failed to read ols.json file: %v", err),
		)
	}

	json_err := json.unmarshal(
		config_file,
		&config,
		json.DEFAULT_SPECIFICATION,
		context.temp_allocator,
	)
	if json_err != nil {
		return nil, reflags.command_fail(
			"mimir build",
			fmt.tprintf("Failed to parse ols.json: %v", json_err),
		)
	}

	result = make([dynamic]string, 0, 8, context.temp_allocator)

	for col in config.collections {
		current := fmt.tprintf("-collection:%s=%s", col.name, col.path)
		append(&result, current)
	}

	return result, nil
}

@(private = "file")
start_build :: proc(
	config: ^Build_Config,
	cwd: string,
) -> (
	Build_Error,
	^reflags.Error,
) {
	if !util.command_exists("odin") {
		return .Command_Not_Found, nil
	}

	output := fmt.tprintf("-out:%s", config.output)
	release_mode := config.release ? "-o:speed" : "-o:none"
	debug_flag := config.release ? "" : "-debug"

	bin_dir, _ := filepath.join(
		{cwd, "bin", config.release ? "release" : "debug"},
		context.temp_allocator,
	)

	if mk_err := os.make_directory(bin_dir); mk_err != nil {
		if !os.exists(bin_dir) {
			return .None, reflags.command_fail(
				"mimir build",
				fmt.tprintf(
					"Failed to create directory '%s': %v",
					bin_dir,
					mk_err,
				),
			)
		}
	}

	exe_extension := ""
	when ODIN_OS == .Windows {
		exe_extension = ".exe"
	}

	project_name := filepath.base(cwd)

	exe_name := fmt.tprintf("%s%s", project_name, exe_extension)

	bin_path, _ := filepath.join(
		{cwd, "bin", config.release ? "release" : "debug", exe_name},
		context.temp_allocator,
	)

	collections, collections_fail := get_collections(cwd)
	if collections_fail != nil {
		return .None, collections_fail
	}
	first_time := !os.exists(bin_path)

	if !config.silent {
		if config.release {
			if !first_time {
				fmt.println(
					cli.color_ansi(ansi.BOLD),
					cli.color_ansi(ansi.FG_BRIGHT_YELLOW),
					"Changes detected. ",
					cli.color_ansi(ansi.RESET),
					cli.color_ansi(ansi.FG_CYAN),
					"Rebuilding project...",
					cli.color_ansi(ansi.RESET),
					sep = "",
				)
			}
			fmt.println(
				cli.color_ansi(ansi.BOLD),
				cli.color_ansi(ansi.FG_BRIGHT_GREEN),
				"   Compiling ",
				cli.color_ansi(ansi.RESET),
				"`",
				config.name,
				"`",
				cli.color_ansi(ansi.FAINT),
				" in release mode",
				cli.color_ansi(ansi.RESET),
				"...",
				sep = "",
			)
		} else {
			if !first_time {
				fmt.println(
					cli.color_ansi(ansi.BOLD),
					cli.color_ansi(ansi.FG_BRIGHT_YELLOW),
					"Changes detected. ",
					cli.color_ansi(ansi.RESET),
					cli.color_ansi(ansi.FG_CYAN),
					"Rebuilding project...",
					cli.color_ansi(ansi.RESET),
					sep = "",
				)
			}
			fmt.println(
				cli.color_ansi(ansi.BOLD),
				cli.color_ansi(ansi.FG_BRIGHT_GREEN),
				"   Compiling ",
				cli.color_ansi(ansi.RESET),
				"`",
				config.name,
				"`",
				cli.color_ansi(ansi.FAINT),
				" in debug mode",
				cli.color_ansi(ansi.RESET),
				"...",
				sep = "",
			)
		}
	}

	command := [dynamic]string {
		"odin",
		"build",
		config.src_path,
		output,
		release_mode,
		debug_flag,
		"-vet",
	}
	if config.is_file {
		append(&command, "-file")
	}
	defer delete(command)

	append(&command, ..collections[:])
	append(&command, ..config.compiler_flags)

	build_command := os.Process_Desc {
		command     = command[:],
		working_dir = cwd,
		stderr      = os.stderr,
		stdout      = os.stdout,
	}

	build_process, exec_err := os.process_start(build_command)
	if exec_err != nil {
		return .Spawn_Failure, reflags.command_fail(
			"mimir build",
			fmt.tprintf("Failed to spawn the Odin compiler: %v", exec_err),
		)
	}

	proc_state, _ := os.process_wait(build_process)

	if proc_state.exit_code != 0 {
		return .Compilation_Failure, reflags.command_fail(
			"mimir build",
			fmt.tprintf(
				"Compilation failed (exit code: %d)",
				proc_state.exit_code,
			),
			proc_state.exit_code,
		)
	}

	binary_path, _ := filepath.join(
		{cwd, config.output},
		context.temp_allocator,
	)
	flags_path := fmt.tprintf("%s.mimir-flags", binary_path)
	flags_content := strings.join(
		config.compiler_flags,
		"\x00",
		context.temp_allocator,
	)
	if write_err := os.write_entire_file(
		flags_path,
		transmute([]u8)flags_content,
	); write_err != nil {
		return .None, reflags.command_fail(
			"mimir build",
			fmt.tprintf(
				"Failed to save compiler flags for '%s': %v",
				config.name,
				write_err,
			),
		)
	}

	if !config.silent {
		fmt.println(
			cli.color_ansi(ansi.BOLD),
			cli.color_ansi(ansi.FG_BRIGHT_GREEN),
			"    Finished ",
			cli.color_ansi(ansi.RESET),
			"successfully in ",
			cli.color_ansi(ansi.BOLD),
			proc_state.user_time,
			cli.color_ansi(ansi.RESET),
			sep = "",
		)
	}

	return .None, nil
}

@(private = "file")
needs_rebuild :: proc(source_path, binary_path: string) -> bool {
	bin_info, bin_err := os.stat(binary_path, context.temp_allocator)
	if bin_err != nil {
		return true
	}

	src_info, src_err := os.stat(source_path, context.temp_allocator)
	if src_err != nil {
		reflags.command_error(
			"mimir build",
			fmt.tprintf("Source path error: %v", src_err),
		)
		return true
	}

	if !(src_info.type == .Directory) {
		return(
			src_info.modification_time._nsec >
			bin_info.modification_time._nsec \
		)
	}

	latest_src_mod := src_info.modification_time
	walker := os.walker_create(source_path)
	defer os.walker_destroy(&walker)

	for info in os.walker_walk(&walker) {
		if filepath.ext(info.fullpath) == ".odin" &&
		   info.modification_time._nsec > latest_src_mod._nsec {
			latest_src_mod = info.modification_time
		}
	}

	return latest_src_mod._nsec > bin_info.modification_time._nsec
}

@(private = "file")
compiler_flags_match :: proc(binary_path: string, flags: []string) -> bool {
	flags_path := fmt.tprintf("%s.mimir-flags", binary_path)
	if !os.exists(flags_path) {
		return len(flags) == 0
	}

	cached_flags, err := os.read_entire_file(
		flags_path,
		context.temp_allocator,
	)
	if err != nil {
		return false
	}

	expected := strings.join(flags, "\x00", context.temp_allocator)
	return string(cached_flags) == expected
}

handle_build :: proc(args: reflags.Parsed_Args) -> ^reflags.Error {
	release := reflags.get_bool(args, "release")
	silent := reflags.get_bool(args, "silent")
	pkg := reflags.get_string(args, "pkg")
	compiler_flags := reflags.get_strings(args, "cflag")
	defer delete(compiler_flags)

	project_dir, err := os.get_working_directory(context.allocator)
	if err != nil {
		return reflags.command_fail(
			"mimir build",
			"Failed to determine project directory",
		)
	}
	defer delete_string(project_dir)

	target, target_fail := resolve_build_target(
		pkg,
		project_dir,
		"mimir build",
		"build",
		false,
	)
	if target_fail != nil {
		return target_fail
	}
	// resolve_build_target allocates its paths on the heap so the target
	// can outlive temp resets; free it once this handler is done. Default
	// targets hold literals/sub-slices, so only owned copies are freed.
	defer {
		if !target.is_default {
			delete_string(target.src_path)
			delete_string(target.exe_base)
		}
	}
	if target.is_default {
		if fail := require_project(project_dir, "mimir build", "build");
		   fail != nil {
			return fail
		}
	}

	source_abs := target.src_path
	if !filepath.is_abs(source_abs) {
		source_abs, _ = filepath.join(
			{project_dir, target.src_path},
			context.temp_allocator,
		)
	}

	exe_extension := ""
	when ODIN_OS == .Windows {
		exe_extension = ".exe"
	}

	exe_name := fmt.tprintf("%s%s", target.exe_base, exe_extension)

	output: string
	if release {
		output, _ = filepath.join(
			{"bin", "release", exe_name},
			context.allocator,
		)
	} else {
		output, _ = filepath.join(
			{"bin", "debug", exe_name},
			context.allocator,
		)
	}
	defer delete_string(output)
	output_abs, _ := filepath.join(
		{project_dir, output},
		context.temp_allocator,
	)
	if !silent &&
	   !needs_rebuild(source_abs, output_abs) &&
	   compiler_flags_match(output_abs, compiler_flags) {
		fmt.println(
			cli.color_ansi(ansi.BOLD),
			cli.color_ansi(ansi.FG_BRIGHT_GREEN),
			"  No rebuild ",
			cli.color_ansi(ansi.RESET),
			cli.color_ansi(ansi.FG_BRIGHT_CYAN),
			"Already at latest change",
			cli.color_ansi(ansi.RESET),
			sep = "",
		)
		return nil
	}

	bin_dir, _ := filepath.join({project_dir, "bin"}, context.temp_allocator)
	if mk_err := os.make_directory(bin_dir); mk_err != nil {
		if !os.exists(bin_dir) {
			return reflags.command_fail(
				"mimir build",
				fmt.tprintf(
					"Failed to create directory '%s': %v",
					bin_dir,
					mk_err,
				),
			)
		}
	}

	config := Build_Config {
		name           = target.exe_base,
		src_path       = target.src_path,
		output         = output,
		compiler_flags = compiler_flags,
		release        = release,
		silent         = silent,
		is_file        = target.is_file,
	}
	build_err, build_fail := start_build(&config, project_dir)
	if build_fail != nil {
		return build_fail
	}
	if build_err != .None {
		return reflags.command_fail(
			"mimir build",
			fmt.tprintf("%v", build_err),
		)
	}

	return nil
}

handle_build_cwd :: proc(
	args: reflags.Parsed_Args,
	cwd: string,
) -> (
	rebuild: bool,
	fail: ^reflags.Error,
) {
	project_dir := cwd

	release :=
		args.command.name == "install" ? true : reflags.get_bool(args, "release")
	silent :=
		args.command.name == "install" ? false : reflags.get_bool(args, "silent")
	pkg := reflags.get_string(args, "pkg")
	compiler_flags := reflags.get_strings(args, "cflag")
	defer delete(compiler_flags)

	cmd_label := fmt.tprintf("mimir %s", args.command.name)
	target, target_fail := resolve_build_target(
		pkg,
		project_dir,
		cmd_label,
		args.command.name,
		args.command.name == "run",
	)
	if target_fail != nil {
		return false, target_fail
	}
	// resolve_build_target allocates its paths on the heap so the target
	// can outlive temp resets; free it once this handler is done. Default
	// targets hold literals/sub-slices, so only owned copies are freed.
	defer {
		if !target.is_default {
			delete_string(target.src_path)
			delete_string(target.exe_base)
		}
	}
	if target.is_default {
		if guard_fail := require_project(
			project_dir,
			cmd_label,
			args.command.name,
		); guard_fail != nil {
			return false, guard_fail
		}
	}

	source_abs := target.src_path
	if !filepath.is_abs(source_abs) {
		source_abs, _ = filepath.join(
			{project_dir, target.src_path},
			context.temp_allocator,
		)
	}

	exe_extension := ""
	when ODIN_OS == .Windows {
		exe_extension = ".exe"
	}

	exe_name := fmt.tprintf("%s%s", target.exe_base, exe_extension)

	output: string
	if release {
		output, _ = filepath.join(
			{"bin", "release", exe_name},
			context.allocator,
		)
	} else {
		output, _ = filepath.join(
			{"bin", "debug", exe_name},
			context.allocator,
		)
	}
	defer delete_string(output)

	output_abs, _ := filepath.join(
		{project_dir, output},
		context.temp_allocator,
	)
	if !needs_rebuild(source_abs, output_abs) &&
	   compiler_flags_match(output_abs, compiler_flags) {
		fmt.println(
			cli.color_ansi(ansi.BOLD),
			cli.color_ansi(ansi.FG_BRIGHT_GREEN),
			"  No rebuild ",
			cli.color_ansi(ansi.RESET),
			cli.color_ansi(ansi.FG_BRIGHT_CYAN),
			"Already at latest change",
			cli.color_ansi(ansi.RESET),
			sep = "",
		)
		return false, nil
	}

	bin_dir, _ := filepath.join({project_dir, "bin"}, context.temp_allocator)
	if mk_err := os.make_directory(bin_dir); mk_err != nil {
		if !os.exists(bin_dir) {
			return false, reflags.command_fail(
				"mimir build",
				fmt.tprintf(
					"Failed to create directory '%s': %v",
					bin_dir,
					mk_err,
				),
			)
		}
	}

	config := Build_Config {
		name           = target.exe_base,
		src_path       = target.src_path,
		output         = output,
		compiler_flags = compiler_flags,
		release        = release,
		silent         = silent,
		is_file        = target.is_file,
	}

	build_err, build_fail := start_build(&config, cwd)
	if build_fail != nil {
		return false, build_fail
	}
	if build_err != .None {
		return false, reflags.command_fail(
			"mimir build",
			fmt.tprintf("%v", build_err),
		)
	}

	return true, nil
}
