package main

import "base:intrinsics"
import "core:fmt"
import "core:math"
import "core:math/rand"
import "core:mem"
import "core:rexcode/isa/ppc/tablegen"
import "core:strings"

Sema_Global_Binding :: struct {
	syntax:   ^Ast_Binding,
	value:    Ir_Index,
	constant: bool,
	state:    enum {
		Hoisted,
		In_Progress,
		Analyzed,
	},
}

Sema_Local_Binding :: struct {
	position: Position,
	value:    Ir_Index,
	constant: bool,
}

Scope :: struct {
	parent: ^Scope,
	locals: map[string]Sema_Local_Binding,
}

make_scope :: proc(parent: ^Scope) -> Scope {
	return {parent = parent, locals = make(map[string]Sema_Local_Binding)}
}

scope_lookup :: proc(s: ^Scope, name: string) -> (Sema_Local_Binding, bool) {
	s := s

	for s != nil {
		if local, ok := s.locals[name]; ok {
			return local, ok
		}

		s = s.parent
	}

	return {}, false
}

scope_add :: proc(s: ^Scope, name: string, value: Ir_Index, constant: bool, position: Position) {
	s.locals[name] = {
		value    = value,
		constant = constant,
		position = position,
	}
}

Ir_Instruction_Position :: struct {
	block:       Ir_Index,
	instruction: Ir_Index,
}

Sema :: struct {
	ast:         ^Ast,
	ir:          Ir,
	globals:     map[string]Sema_Global_Binding,
	function:    Ir_Index,
	block:       Ir_Index,
	scope:       Scope,
	loop_breaks: [dynamic]Ir_Instruction_Position,
	loop_repeat: Ir_Index,
}

sema_init :: proc(s: ^Sema, ast: ^Ast) {
	s.ast = ast
	s.function = IR_INVALID
	s.block = IR_INVALID
	s.scope = make_scope(nil)
	s.globals = make(map[string]Sema_Global_Binding)
}

sema_error :: proc(position: Position, format: string, args: ..any) {
	fmt.eprintf("%v:%v:%v: semantic error: ", position.file_path, position.line, position.column)
	fmt.eprintfln(format, args = args)
}

sema_redeclaration_error :: proc(
	position: Position,
	existing_position: Position,
	redeclared_name: string,
) {
	sema_error(
		position,
		"'%s' is already declared, first declaration is at %v:%v:%v",
		redeclared_name,
		existing_position.file_path,
		existing_position.line,
		existing_position.column,
	)
}

type_to_string :: proc(s: ^Sema, type_id: Ir_Index, builder: ^strings.Builder) {
	type := s.ir.types[type_id]

	switch type.tag {
	case .Unsigned_Int:
		fmt.sbprintf(builder, "u%v", type.a)

	case .Signed_Int:
		fmt.sbprintf(builder, "s%v", type.a)

	case .Float:
		fmt.sbprintf(builder, "f%v", type.a)

	case .Untyped_Int:
		strings.write_string(builder, "<untyped int>")

	case .Untyped_Float:
		strings.write_string(builder, "<untyped float>")

	case .Bool:
		strings.write_string(builder, "bool")

	case .Void:
		strings.write_string(builder, "void")

	case .Type:
		strings.write_string(builder, "type")

	case .Single_Pointer:
		strings.write_byte(builder, '*')
		type_to_string(s, type.a, builder)

	case .Multi_Pointer:
		strings.write_string(builder, "[*]")
		type_to_string(s, type.a, builder)

	case .Struct:
		if type.a != IR_INVALID {
			fmt.sbprintf(builder, "<struct '%s'>", s.ir.names[type.a])
		} else {
			strings.write_string(builder, "struct {")

			fields_base := s.ir.extra[type.b]
			fields_count := s.ir.extra[type.b + 1]

			for i in 0 ..< fields_count {
				name := s.ir.names[s.ir.extra[fields_base + 0 + i * 2]]
				type := s.ir.extra[fields_base + 1 + i * 2]

				fmt.sbprintf(builder, "%v : ", name)
				type_to_string(s, type, builder)

				if fields_count > 0 && i != fields_count - 1 {
					fmt.sbprint(builder, ", ")
				}
			}

			strings.write_string(builder, "}")
		}

	case .Enum:
		if type.a != IR_INVALID {
			fmt.sbprintf(builder, "<enum '%s'>", s.ir.names[type.a])
		} else {
			strings.write_string(builder, "enum")

			backing_type := s.ir.extra[type.b + 0]
			fields_base := s.ir.extra[type.b + 1]
			fields_count := s.ir.extra[type.b + 2]

			type_to_string(s, backing_type, builder)

			strings.write_string(builder, "{")

			for i in 0 ..< fields_count {
				name := s.ir.names[s.ir.extra[fields_base + 0 + i * 2]]

				fmt.sbprint(builder, name)

				if fields_count > 0 && i != fields_count - 1 {
					fmt.sbprint(builder, ", ")
				}
			}

			strings.write_string(builder, "}")
		}

	case .Slice:
		strings.write_string(builder, "[]")
		type_to_string(s, type.a, builder)

	case .Array:
		fmt.sbprintf(builder, "[%v]", type.b)
		type_to_string(s, type.a, builder)

	case .Function:
		strings.write_string(builder, "fn (")

		parameters_count := s.ir.extra[type.a]

		for i in 0 ..< parameters_count {
			if i > 0 do strings.write_string(builder, ", ")

			type_to_string(s, s.ir.extra[type.a + 1 + i], builder)
		}

		strings.write_string(builder, ") -> ")

		type_to_string(s, type.b, builder)
	}
}

type_to_string_temp :: proc(s: ^Sema, type_id: Ir_Index) -> string {
	builder: strings.Builder
	strings.builder_init_len_cap(&builder, 0, 32, context.temp_allocator)
	type_to_string(s, type_id, &builder)
	return strings.to_string(builder)
}

// NOTE(yhya): This is a naive O(n) algorithm for interning, if intern_type is a hotspot in the future
//			   We can replace it with a custom hash map, but I will not do it currently
intern_type :: proc(s: ^Sema, tag: Ir_Type_Tag, a: Ir_Index, b: Ir_Index) -> Ir_Index {
	type := Ir_Type {
		tag = tag,
		a   = a,
		b   = b,
	}

	retry: for other, index in s.ir.types {
		if type.tag != other.tag do continue retry

		// all structs are unique
		if type.tag == .Struct do continue retry

		if type.tag == .Function {
			return_type := type.b
			other_return_type := other.b

			if return_type != other_return_type do continue retry

			parameter_types_count := s.ir.extra[type.a]
			other_parameter_types_count := s.ir.extra[other.a]

			if parameter_types_count != other_parameter_types_count do continue retry

			parameter_types_base := type.a + 1
			other_parameter_types_base := other.a + 1

			for i in 0 ..< parameter_types_count {
				if s.ir.extra[parameter_types_base + i] !=
				   s.ir.extra[other_parameter_types_base + i] {
					continue retry
				}
			}

			return Ir_Index(index)
		} else if type == other {
			return Ir_Index(index)
		}
	}

	index := Ir_Index(len(s.ir.types))

	append(&s.ir.types, type)

	return index
}

unchecked_value_as_type :: proc(s: ^Sema, value_id: Ir_Index) -> Ir_Index {
	return s.ir.values[value_id].a
}

append_value_with_struct :: proc(s: ^Sema, value: Ir_Value) -> Ir_Index {
	index := Ir_Index(len(s.ir.values))

	append(&s.ir.values, value)

	return index
}

append_value :: proc(
	s: ^Sema,
	type: Ir_Index,
	tag: Ir_Value_Tag,
	a: Ir_Index,
	b: Ir_Index,
) -> Ir_Index {
	value := Ir_Value {
		type = type,
		tag  = tag,
		a    = a,
		b    = b,
	}

	return append_value_with_struct(s, value)
}

append_instruction :: proc(
	s: ^Sema,
	tag: Ir_Instruction_Tag,
	a: Ir_Index,
	b: Ir_Index,
	c: Ir_Index,
) -> Ir_Index {
	instruction := Ir_Instruction {
		tag = tag,
		a   = a,
		b   = b,
		c   = c,
	}

	function := &s.ir.functions[s.function]

	block := &function.blocks[s.block]

	if ends_with_terminator(s) {
		return IR_INVALID
	}

	index := Ir_Index(len(block.instructions))

	append(&block.instructions, instruction)

	return index
}

is_const_value :: proc(s: ^Sema, value_id: Ir_Index) -> bool {
	value := s.ir.values[value_id]

	switch value.tag {
	case .Int,
	     .Float,
	     .Bool,
	     .Zero,
	     .Null,
	     .Type,
	     .Function,
	     .Foreign_Function,
	     .Generic_Function,
	     .String:
		return true

	case .Negate, .Bool_Not, .Bit_Not, .Cast:
		return is_const_value(s, value.a)

	case .Add,
	     .Sub,
	     .Mul,
	     .Div,
	     .Mod,
	     .Bit_Or,
	     .Bit_Xor,
	     .Bit_And,
	     .Bit_Shl,
	     .Bit_Shr,
	     .Eql,
	     .Neq,
	     .Lt,
	     .Gt,
	     .Lte,
	     .Gte:
		return is_const_value(s, value.a) && is_const_value(s, value.b)

	case .Get_Slice_Ptr, .Get_Slice_Len:
		return is_const_value(s, value.a)

	case .Slice:
		start := s.ir.extra[value.b]
		end := s.ir.extra[value.b + 1]

		return is_const_value(s, value.a) && is_const_value(s, start) && is_const_value(s, end)

	case .Struct:
		fields_base := value.a
		fields_count := value.b

		for i in 0 ..< fields_count {
			if !is_const_value(s, s.ir.extra[fields_base + i]) do return false
		}

		return true

	case .Global,
	     .Alloca,
	     .Call,
	     .Parameter,
	     .Get_Element_Ptr,
	     .Get_Struct_Field,
	     .Get_Array_Element,
	     .Load:
		return false
	}

	return false
}

can_fit_into_int_type :: proc(position: Position, v: $T, desired_type: Ir_Type) -> bool {
	bits_available := uint(desired_type.a)

	when intrinsics.type_is_float(T) {
		if v < 0 && desired_type.tag != .Signed_Int {
			sema_error(
				position,
				"negative value '%v' can not fit into unsigned type 'u%v'",
				v,
				bits_available,
			)

			return false
		}

		if v - T(u64(v)) != 0 {
			sema_error(
				position,
				"'%v' can not fit into '%v%v' since it has decimal points",
				v,
				desired_type.tag == .Signed_Int ? 's' : 'u',
				bits_available,
			)

			return false
		}
	}

	helper :: proc(n: $T, signed: bool) -> uint {
		return uint(math.ceil(math.log2(f64(n + ((signed && (n > 0)) ? 1 : 0)) + 1)))
	}

	bits_needed := helper(v, signed = desired_type.tag == .Signed_Int)

	if bits_available < bits_needed {
		sema_error(
			position,
			"'%v' needs %v or more bits which the type '%v%v' does not have",
			v,
			bits_needed,
			desired_type.tag == .Signed_Int ? 's' : 'u',
			bits_available,
		)

		return false
	}

	return true
}

can_fit_into_float_type :: proc(position: Position, v: $T, desired_type: Ir_Type) -> bool {
	can_fit: bool

	helper :: proc($T: typeid, v: $A) -> bool {
		return f64(T(v)) == f64(v)
	}

	switch desired_type.a {
	case 16:
		can_fit = helper(f16, v)
	case 32:
		can_fit = helper(f32, v)
	case 64:
		can_fit = helper(f64, v)
	case:
		unreachable()
	}

	if !can_fit {
		sema_error(position, "'%v' can not fit into 'f%v'", v, desired_type.a)

		return false
	}

	return true
}

can_cast_untyped_value :: proc(
	s: ^Sema,
	position: Position,
	value_id: Ir_Index,
	desired_type_id: Ir_Index,
) -> bool {
	value := s.ir.values[value_id]
	value_type := s.ir.types[value.type]
	desired_type := s.ir.types[desired_type_id]

	if value_type.tag == .Untyped_Int {
		if !is_int_type(desired_type) {
			sema_error(
				position,
				"untyped integer can not cast into '%v'",
				type_to_string_temp(s, desired_type_id),
			)

			return false
		}

		if desired_type.tag == .Untyped_Int do return true

		if value.tag != .Int do return true

		v := extract_int_value(value)

		return can_fit_into_int_type(position, v, desired_type)
	} else if value_type.tag == .Untyped_Float {
		if !is_float_type(desired_type) {
			sema_error(
				position,
				"untyped float can not cast into '%v'",
				type_to_string_temp(s, desired_type_id),
			)

			return false
		}

		if desired_type.tag == .Untyped_Float do return true

		if value.tag != .Float do return true

		v := extract_float_value(value)

		return can_fit_into_float_type(position, v, desired_type)
	}

	return true
}

append_int_value :: proc(s: ^Sema, type: Ir_Index, value: u64) -> Ir_Index {
	upper_bits := Ir_Index(value >> 32)
	lower_bits := Ir_Index(value)

	return append_value(s, type, .Int, upper_bits, lower_bits)
}

extract_int_value :: proc(container: $T) -> u64 {
	upper_bits := u64(container.a)
	lower_bits := u64(container.b)

	return (upper_bits << 32) | lower_bits
}

extract_string_value :: proc(s: ^Sema, container: $T) -> string {
	return string(s.ir.strings[container.a:][:container.b])
}

append_float_value :: proc(s: ^Sema, type: Ir_Index, value: f64) -> Ir_Index {
	value_reinterpreted := transmute(u64)value

	upper_bits := Ir_Index(value_reinterpreted >> 32)
	lower_bits := Ir_Index(value_reinterpreted)

	return append_value(s, type, .Float, upper_bits, lower_bits)
}

extract_float_value :: proc(container: $T) -> f64 {
	upper_bits := u64(container.a)
	lower_bits := u64(container.b)

	return transmute(f64)((upper_bits << 32) | lower_bits)
}

check_type_compatibility :: proc(
	s: ^Sema,
	position: Position,
	provided: Ir_Index,
	expected: Ir_Index,
) -> bool {
	if provided != expected {
		sema_error(
			position,
			"expected '%s', got '%s'",
			type_to_string_temp(s, expected),
			type_to_string_temp(s, provided),
		)

		return false
	}

	return true
}

analyze :: proc(s: ^Sema) -> bool {
	hoist_global_bindings(s, s.ast.global_constants[:], constant = true) or_return
	hoist_global_bindings(s, s.ast.global_variables[:], constant = false) or_return

	for _, &binding in s.globals {
		if binding.state == .Analyzed do continue

		analyze_global_binding(s, &binding) or_return
	}

	return true
}

hoist_global_bindings :: proc(s: ^Sema, bindings: []Ast_Binding, constant: bool) -> bool {
	for &binding in bindings {
		if existing, ok := s.globals[binding.name.value]; ok {
			sema_redeclaration_error(
				binding.name.position,
				existing.syntax.name.position,
				binding.name.value,
			)

			return false
		}

		s.globals[binding.name.value] = {
			state    = .Hoisted,
			syntax   = &binding,
			value    = IR_INVALID,
			constant = constant,
		}
	}

	return true
}

analyze_global_binding :: proc(s: ^Sema, binding: ^Sema_Global_Binding) -> bool {
	binding.state = .In_Progress

	explicit_type := IR_INVALID

	if binding.syntax.type != AST_INVALID {
		type_meta := intern_type(s, .Type, 0, 0)

		type_value := analyze_expr(s, type_meta, binding.syntax.type)

		if type_value == IR_INVALID do return false

		if s.ir.values[type_value].type != type_meta {
			sema_error(
				binding.syntax.name.position,
				"expected a type, got '%s'",
				type_to_string_temp(s, s.ir.values[type_value].type),
			)
			return false
		}

		explicit_type = unchecked_value_as_type(s, type_value)
	}

	if binding.syntax.value == AST_INVALID {
		assert(explicit_type != IR_INVALID)

		binding.value = append_value(s, explicit_type, .Zero, 0, 0)
	} else {
		binding.value = analyze_expr(
			s,
			explicit_type,
			binding.syntax.value,
			binding.syntax.name.value,
			binding,
		)

		if binding.value == IR_INVALID do return false

		if explicit_type != IR_INVALID && !check_type_compatibility(s, binding.syntax.name.position, s.ir.values[binding.value].type, explicit_type) do return false
	}

	if !is_const_value(s, binding.value) {
		sema_error(binding.syntax.name.position, "initializer is not a constant value")

		return false
	}

	if !binding.constant {
		initializer := s.ir.values[binding.value]

		if s.ir.types[initializer.type].tag == .Untyped_Int {
			initializer.type = intern_type(s, .Signed_Int, 64, 0)

			binding.value = append_value_with_struct(s, initializer)
		} else if s.ir.types[initializer.type].tag == .Untyped_Float {
			initializer.type = intern_type(s, .Float, 64, 0)

			binding.value = append_value_with_struct(s, initializer)
		}

		index := Ir_Index(len(s.ir.globals))

		append(&s.ir.globals, Ir_Global{name = binding.syntax.name, value = binding.value})

		initializer_pointer_type := intern_type(s, .Single_Pointer, initializer.type, 0)

		binding.value = append_value(s, initializer_pointer_type, .Global, index, 0)
	}

	binding.state = .Analyzed

	return true
}

analyze_expr :: proc(
	s: ^Sema,
	result_type: Ir_Index,
	node_id: Ast_Index,
	name: Maybe(string) = nil,
	binding: Maybe(^Sema_Global_Binding) = nil,
) -> Ir_Index {
	node := s.ast.nodes[node_id]
	position := s.ast.positions[node_id]

	#partial switch node.tag {
	case .Identifier:
		return analyze_identifier(s, result_type, node, position)

	case .String:
		return analyze_string(s, result_type, node, position)

	case .Int:
		return analyze_int(s, result_type, node, position)

	case .Float:
		return analyze_float(s, result_type, node, position)

	case .True:
		return analyze_bool(s, result_type, true, position)

	case .False:
		return analyze_bool(s, result_type, false, position)

	case .Struct:
		return analyze_struct(s, result_type, node, position)

	case .Untyped_Struct:
		return analyze_untyped_struct(s, result_type, node, position)

	case .Untyped_Enum_Variant:
		return analyze_untyped_enum_variant(s, result_type, node, position)

	case .Null:
		return analyze_null(s, result_type, position)

	case .Foreign_Function:
		return analyze_foreign_function(s, result_type, node, position, name, binding)

	case .Function:
		return analyze_function(s, result_type, node, position, name, binding)

	case .Call:
		return analyze_call(s, result_type, node, position)

	case .Bool_Not:
		return analyze_bool_not(s, result_type, node, position)

	case .Bit_Not:
		return analyze_bit_not(s, result_type, node, position)

	case .Negate:
		return analyze_negate(s, result_type, node, position)

	case .Reference:
		return analyze_reference(s, result_type, node, position)

	case .Dereference:
		return analyze_dereference(s, result_type, node, position)

	case .Add:
		return analyze_arithmetic_operation(s, result_type, node, position, .Add)

	case .Sub:
		return analyze_arithmetic_operation(s, result_type, node, position, .Sub)

	case .Mul:
		return analyze_arithmetic_operation(s, result_type, node, position, .Mul)

	case .Div:
		return analyze_arithmetic_operation(s, result_type, node, position, .Div)

	case .Mod:
		return analyze_arithmetic_operation(s, result_type, node, position, .Mod)

	case .Bit_Or:
		return analyze_bitwise_operation(s, result_type, node, position, .Bit_Or)

	case .Bit_Xor:
		return analyze_bitwise_operation(s, result_type, node, position, .Bit_Xor)

	case .Bit_And:
		return analyze_bitwise_operation(s, result_type, node, position, .Bit_And)

	case .Bit_Shl:
		return analyze_bitwise_operation(s, result_type, node, position, .Bit_Shl)

	case .Bit_Shr:
		return analyze_bitwise_operation(s, result_type, node, position, .Bit_Shr)

	case .Eql:
		return analyze_equality_operation(s, result_type, node, position, .Eql)

	case .Neq:
		return analyze_equality_operation(s, result_type, node, position, .Neq)

	case .Lt:
		return analyze_ordering_operation(s, result_type, node, position, .Lt)

	case .Lte:
		return analyze_ordering_operation(s, result_type, node, position, .Lte)

	case .Gt:
		return analyze_ordering_operation(s, result_type, node, position, .Gt)

	case .Gte:
		return analyze_ordering_operation(s, result_type, node, position, .Gte)

	case .Unsigned_Int_Type:
		return analyze_primitive_type(s, result_type, position, .Unsigned_Int, Ir_Index(node.a))

	case .Signed_Int_Type:
		return analyze_primitive_type(s, result_type, position, .Signed_Int, Ir_Index(node.a))

	case .Float16_Type:
		return analyze_primitive_type(s, result_type, position, .Float, 16)

	case .Float32_Type:
		return analyze_primitive_type(s, result_type, position, .Float, 32)

	case .Float64_Type:
		return analyze_primitive_type(s, result_type, position, .Float, 64)

	case .Bool_Type:
		return analyze_primitive_type(s, result_type, position, .Bool)

	case .Void_Type:
		return analyze_primitive_type(s, result_type, position, .Void)

	case .Function_Type:
		return analyze_function_type(s, result_type, node, position)

	case .Single_Pointer_Type:
		return analyze_pointer_type(s, result_type, node, position, .Single_Pointer)

	case .Multi_Pointer_Type:
		return analyze_pointer_type(s, result_type, node, position, .Multi_Pointer)

	case .Slice_Type:
		return analyze_pointer_type(s, result_type, node, position, .Slice)

	case .Array_Type:
		return analyze_array_type(s, result_type, node, position)

	case .Struct_Type:
		return analyze_struct_type(s, result_type, node, position, name)

	case .Enum_Type:
		return analyze_enum_type(s, result_type, node, position, name)

	case .Subscript:
		return analyze_subscript(s, result_type, node, position)

	case .Multi_Subscript:
		return analyze_multi_subscript(s, result_type, node, position)

	case .Field_Access:
		return analyze_field_access(s, result_type, node, position)

	case .Generic_Function:
		function_node := s.ast.nodes[node.a]
		function_type_node := s.ast.nodes[function_node.a]
		parameters_node := s.ast.nodes[function_type_node.a]
		parameter_nodes_count := parameters_node.b

		if parameters_node.tag != .Function_Named_Parameters && parameter_nodes_count > 0 {
			sema_error(
				position,
				"regular functions must have named parameters, foreign functions don't",
			)

			return IR_INVALID
		}

		return append_value(
			s,
			intern_type(s, .Void, 0, 0),
			.Generic_Function,
			Ir_Index(node.a),
			Ir_Index(node.b),
		)

	case .Slice:
		return analyze_slice(s, result_type, node, position)

	case:
		sema_error(position, "unhandled expression: %v", node.tag)

		return IR_INVALID
	}
}

analyze_identifier :: proc(
	s: ^Sema,
	result_type_id: Ir_Index,
	node: Ast_Node,
	position: Position,
) -> Ir_Index {
	name := string(s.ast.strings[node.a:][:node.b])

	if local, ok := scope_lookup(&s.scope, name); ok {
		if local.constant {
			local_value := s.ir.values[local.value]
			local_type_id := local_value.type
			local_type := s.ir.types[local_type_id]

			if result_type_id != IR_INVALID {
				if is_untyped_type(local_type) {
					if !can_cast_untyped_value(s, position, local.value, result_type_id) {
						return IR_INVALID
					}

					return append_value(s, result_type_id, .Cast, local.value, 0)
				}
			}

			return local.value
		} else {
			pointer_type := s.ir.types[s.ir.values[local.value].type]

			assert(pointer_type.tag == .Single_Pointer)

			local_type := pointer_type.a

			return append_value(s, local_type, .Load, local.value, 0)
		}
	}

	if binding, ok := &s.globals[name]; ok {
		if binding.state == .In_Progress {
			sema_error(position, "cyclic reference because of using '%s'", name)

			return IR_INVALID
		} else if binding.state == .Hoisted && !analyze_global_binding(s, binding) {
			return IR_INVALID
		}

		assert(binding.state == .Analyzed)

		binding_value := s.ir.values[binding.value]
		binding_type := s.ir.types[binding_value.type]

		actual_value_id := binding.constant ? binding.value : binding_value.a
		actual_value := s.ir.values[actual_value_id]

		actual_type_id := binding.constant ? binding_value.type : binding_type.a
		actual_type := s.ir.types[actual_type_id]

		if result_type_id != IR_INVALID {
			if is_untyped_type(actual_type) {
				if !can_cast_untyped_value(s, position, actual_value_id, result_type_id) {
					return IR_INVALID
				}

				return append_value(s, result_type_id, .Cast, actual_value_id, 0)
			}
		}

		return(
			binding.constant ? binding.value : append_value(s, actual_type_id, .Load, binding.value, 0) \
		)
	}

	sema_error(position, "undeclared name: %s", name)

	return IR_INVALID
}

analyze_string :: proc(
	s: ^Sema,
	result_type_id: Ir_Index,
	node: Ast_Node,
	position: Position,
) -> Ir_Index {
	u8_type := intern_type(s, .Unsigned_Int, 8, 0)
	string_type := intern_type(s, .Slice, u8_type, 0)

	index := len(s.ir.strings)

	append(&s.ir.strings, ..s.ast.strings[node.a:][:node.b])

	count := node.b

	if result_type_id != IR_INVALID &&
	   s.ir.types[result_type_id].tag == .Multi_Pointer &&
	   s.ir.types[result_type_id].a == u8_type {
		return append_value(
			s,
			result_type_id,
			.Get_Slice_Ptr,
			append_value(s, string_type, .String, Ir_Index(index), Ir_Index(count)),
			0,
		)
	} else {
		return append_value(s, string_type, .String, Ir_Index(index), Ir_Index(count))
	}
}

analyze_int :: proc(
	s: ^Sema,
	result_type_id: Ir_Index,
	node: Ast_Node,
	position: Position,
) -> Ir_Index {
	v := extract_int_value(node)

	if result_type_id == IR_INVALID {
		return append_int_value(s, intern_type(s, .Untyped_Int, 0, 0), v)
	}

	result_type := s.ir.types[result_type_id]

	if is_float_type(result_type) {
		if !can_fit_into_float_type(position, v, result_type) do return IR_INVALID

		return append_float_value(s, result_type_id, f64(v))
	} else if !is_int_type(result_type) {
		sema_error(
			position,
			"did not expect an integer, expected '%s'",
			type_to_string_temp(s, result_type_id),
		)

		return IR_INVALID
	}

	if !can_fit_into_int_type(position, v, result_type) do return IR_INVALID

	return append_int_value(s, result_type_id, v)
}

analyze_float :: proc(
	s: ^Sema,
	result_type_id: Ir_Index,
	node: Ast_Node,
	position: Position,
) -> Ir_Index {
	v := extract_float_value(node)

	if result_type_id == IR_INVALID {
		return append_float_value(s, intern_type(s, .Untyped_Float, 0, 0), v)
	}

	result_type := s.ir.types[result_type_id]

	if is_int_type(result_type) {
		if !can_fit_into_int_type(position, v, result_type) do return IR_INVALID

		return append_int_value(s, result_type_id, u64(v))
	} else if !is_float_type(result_type) {
		sema_error(
			position,
			"did not expect a float, expected '%s'",
			type_to_string_temp(s, result_type_id),
		)

		return IR_INVALID
	}

	if !can_fit_into_float_type(position, v, result_type) do return IR_INVALID

	return append_float_value(s, result_type_id, v)
}

analyze_bool :: proc(
	s: ^Sema,
	result_type_id: Ir_Index,
	value: bool,
	position: Position,
) -> Ir_Index {
	bool_type := intern_type(s, .Bool, 0, 0)

	return append_value(s, bool_type, .Bool, Ir_Index(value), 0)
}

analyze_slice :: proc(
	s: ^Sema,
	result_type_id: Ir_Index,
	node: Ast_Node,
	position: Position,
) -> Ir_Index {
	target := analyze_expr(s, IR_INVALID, node.a)

	if target == IR_INVALID do return IR_INVALID

	target_type_id := s.ir.values[target].type
	target_type := s.ir.types[target_type_id]

	start_node := s.ast.extra[node.b]
	end_node := s.ast.extra[node.b + 1]

	array_length_hint := max(u64)

	if s.ir.values[target].tag == .Load {
		if target_type.tag == .Array {
			array_length_hint = u64(target_type.b)
			target_type_id = intern_type(s, .Multi_Pointer, target_type.a, 0)
			target_type = s.ir.types[target_type_id]
			target = append_value(s, target_type_id, .Cast, s.ir.values[target].a, 0)
		}
	}

	if target_type.tag == .Single_Pointer {
		child_type_id := target_type.a
		child_type := s.ir.types[child_type_id]

		if child_type.tag == .Multi_Pointer || child_type.tag == .Slice {
			target = append_value(s, child_type_id, .Load, target, 0)
			target_type_id = child_type_id
			target_type = child_type
		} else if child_type.tag == .Array {
			array_length_hint = u64(child_type.b)
			target_type_id = intern_type(s, .Multi_Pointer, child_type.a, 0)
			target_type = s.ir.types[target_type_id]
			target = append_value(s, target_type_id, .Cast, target, 0)
		} else {
			sema_error(position, "cannot slice a '%s'", type_to_string_temp(s, target_type_id))

			return IR_INVALID
		}
	}

	start := IR_INVALID
	end := IR_INVALID

	#partial switch target_type.tag {
	case .Multi_Pointer:
		if start_node == AST_INVALID {
			start = append_int_value(s, intern_type(s, .Unsigned_Int, 64, 0), 0)
		} else {
			start = analyze_expr(s, IR_INVALID, start_node)

			if start == IR_INVALID do return IR_INVALID
		}

		if end_node == AST_INVALID {
			if array_length_hint == max(u64) {
				sema_error(
					position,
					"slice end cannot be inferred since the target is a multi-pointer",
				)

				return IR_INVALID
			} else {
				end = append_int_value(s, intern_type(s, .Unsigned_Int, 64, 0), array_length_hint)
			}
		} else {
			end = analyze_expr(s, IR_INVALID, end_node)

			if end == IR_INVALID do return IR_INVALID
		}

	case .Slice:
		if start_node == AST_INVALID {
			start = append_int_value(s, intern_type(s, .Unsigned_Int, 64, 0), 0)
		} else {
			start = analyze_expr(s, IR_INVALID, start_node)

			if start == IR_INVALID do return IR_INVALID
		}

		if end_node == AST_INVALID {
			end = append_value(s, intern_type(s, .Unsigned_Int, 64, 0), .Get_Slice_Len, target, 0)
		} else {
			end = analyze_expr(s, IR_INVALID, end_node)

			if end == IR_INVALID do return IR_INVALID
		}

	case .Array:
		if start_node == AST_INVALID {
			start = append_int_value(s, intern_type(s, .Unsigned_Int, 64, 0), 0)
		} else {
			start = analyze_expr(s, IR_INVALID, start_node)

			if start == IR_INVALID do return IR_INVALID
		}

		if end_node == AST_INVALID {
			end = append_int_value(s, intern_type(s, .Unsigned_Int, 64, 0), u64(target_type.b))
		} else {
			end = analyze_expr(s, IR_INVALID, end_node)

			if end == IR_INVALID do return IR_INVALID
		}

	case:
		sema_error(position, "cannot slice a '%s'", type_to_string_temp(s, target_type_id))

		return IR_INVALID
	}

	child_type_id := target_type.a

	start_type_id := s.ir.values[start].type
	start_type := s.ir.types[start_type_id]

	end_type_id := s.ir.values[end].type
	end_type := s.ir.types[end_type_id]

	if !is_int_type(start_type) || start_type.tag == .Signed_Int {
		sema_error(
			position,
			"slice start must be an unsigned integer, got '%s'",
			type_to_string_temp(s, start_type_id),
		)

		return IR_INVALID
	}

	if !is_int_type(end_type) || end_type.tag == .Signed_Int {
		sema_error(
			position,
			"slice end must be an unsigned integer, got '%s'",
			type_to_string_temp(s, end_type_id),
		)

		return IR_INVALID
	}

	if s.ir.values[start].tag == .Int && s.ir.values[end].tag == .Int {
		start_val := extract_int_value(s.ir.values[start])
		end_val := extract_int_value(s.ir.values[end])

		if start_val > end_val {
			sema_error(
				position,
				"slice start index (%d) cannot be greater than end index (%d)",
				start_val,
				end_val,
			)
			return IR_INVALID
		}

		if target_type.tag == .Array && end_val > u64(target_type.b) {
			sema_error(
				position,
				"slice end index (%d) out of bounds for array of length %d",
				end_val,
				target_type.b,
			)
			return IR_INVALID
		}
	}

	b := Ir_Index(len(s.ir.extra))

	append(&s.ir.extra, start, end)

	return append_value(s, intern_type(s, .Slice, child_type_id, 0), .Slice, target, b)
}

analyze_struct :: proc(
	s: ^Sema,
	result_type_id: Ir_Index,
	node: Ast_Node,
	position: Position,
) -> Ir_Index {
	type_meta := intern_type(s, .Type, 0, 0)

	struct_type_value := analyze_expr(s, type_meta, node.a)

	if struct_type_value == IR_INVALID do return IR_INVALID

	if s.ir.values[struct_type_value].type != type_meta {
		sema_error(
			position,
			"expected a type, got '%s'",
			type_to_string_temp(s, s.ir.values[struct_type_value].type),
		)

		return IR_INVALID
	}

	struct_type_id := s.ir.values[struct_type_value].a

	struct_type := s.ir.types[struct_type_id]

	if struct_type.tag != .Struct {
		sema_error(
			position,
			"expected a struct type, got '%s'",
			type_to_string_temp(s, struct_type_id),
		)

		return IR_INVALID
	}

	fields_map := make(map[string]Ir_Index)

	struct_type_fields_base := s.ir.extra[struct_type.b]
	struct_type_fields_count := s.ir.extra[struct_type.b + 1]

	ast_fields_base := s.ast.extra[node.b]
	ast_fields_count := s.ast.extra[node.b + 1]

	if u32(ast_fields_count) != u32(struct_type_fields_count) {
		sema_error(
			position,
			"expected %v field(s), got %v",
			struct_type_fields_count,
			ast_fields_count,
		)

		return IR_INVALID
	}

	for i in 0 ..< struct_type_fields_count {
		name := s.ir.names[s.ir.extra[struct_type_fields_base + i * 2]]
		type := s.ir.extra[struct_type_fields_base + 1 + i * 2]

		fields_map[name] = type
	}

	for i in 0 ..< ast_fields_count {
		ast_field_name := s.ast.nodes[s.ast.extra[ast_fields_base + i * 2]]
		ast_field_value := s.ast.extra[ast_fields_base + 1 + i * 2]
		ast_field_value_position := s.ast.positions[ast_field_value]

		field_name := string(s.ast.strings[ast_field_name.a:][:ast_field_name.b])

		field_type, found := fields_map[field_name]

		if !found {
			sema_error(
				position,
				"'%s' is not a field in %s",
				field_name,
				type_to_string_temp(s, struct_type_id),
			)

			return IR_INVALID
		}

		field_value := analyze_expr(s, field_type, ast_field_value)

		if field_value == IR_INVALID do return IR_INVALID

		if !check_type_compatibility(s, ast_field_value_position, s.ir.values[field_value].type, field_type) do return IR_INVALID

		fields_map[field_name] = field_value
	}

	fields_base := Ir_Index(len(s.ir.extra))

	for i in 0 ..< struct_type_fields_count {
		name := s.ir.names[s.ir.extra[struct_type_fields_base + i * 2]]
		value := fields_map[name]
		append(&s.ir.extra, value)
	}

	return append_value(s, struct_type_id, .Struct, fields_base, struct_type_fields_count)
}

analyze_untyped_struct :: proc(
	s: ^Sema,
	result_type_id: Ir_Index,
	node: Ast_Node,
	position: Position,
) -> Ir_Index {
	if result_type_id == IR_INVALID {
		sema_error(
			position,
			"could not infer struct type, you must provide a type hint or use a struct literal `T.{}`",
		)

		return IR_INVALID
	}

	struct_type_id := result_type_id

	struct_type := s.ir.types[struct_type_id]

	if struct_type.tag != .Struct {
		sema_error(
			position,
			"inferred type is not a struct type, it was '%s'",
			type_to_string_temp(s, result_type_id),
		)

		return IR_INVALID
	}

	fields_map := make(map[string]Ir_Index)

	struct_type_fields_base := s.ir.extra[struct_type.b]
	struct_type_fields_count := s.ir.extra[struct_type.b + 1]

	ast_fields_base := node.a
	ast_fields_count := node.b

	if u32(ast_fields_count) != u32(struct_type_fields_count) {
		sema_error(
			position,
			"expected %v field(s), got %v",
			struct_type_fields_count,
			ast_fields_count,
		)

		return IR_INVALID
	}

	for i in 0 ..< struct_type_fields_count {
		name := s.ir.names[s.ir.extra[struct_type_fields_base + i * 2]]
		type := s.ir.extra[struct_type_fields_base + 1 + i * 2]

		fields_map[name] = type
	}

	for i in 0 ..< ast_fields_count {
		ast_field_name := s.ast.nodes[s.ast.extra[ast_fields_base + i * 2]]
		ast_field_value := s.ast.extra[ast_fields_base + 1 + i * 2]
		ast_field_value_position := s.ast.positions[ast_field_value]

		field_name := string(s.ast.strings[ast_field_name.a:][:ast_field_name.b])

		field_type, found := fields_map[field_name]

		if !found {
			sema_error(
				position,
				"'%s' is not a field in %s",
				field_name,
				type_to_string_temp(s, struct_type_id),
			)

			return IR_INVALID
		}

		field_value := analyze_expr(s, field_type, ast_field_value)

		if field_value == IR_INVALID do return IR_INVALID

		if !check_type_compatibility(s, ast_field_value_position, s.ir.values[field_value].type, field_type) do return IR_INVALID

		fields_map[field_name] = field_value
	}

	fields_base := Ir_Index(len(s.ir.extra))

	for i in 0 ..< struct_type_fields_count {
		name := s.ir.names[s.ir.extra[struct_type_fields_base + i * 2]]
		value := fields_map[name]
		append(&s.ir.extra, value)
	}

	return append_value(s, struct_type_id, .Struct, fields_base, struct_type_fields_count)

}

analyze_untyped_enum_variant :: proc(
	s: ^Sema,
	result_type_id: Ir_Index,
	node: Ast_Node,
	position: Position,
) -> Ir_Index {
	if result_type_id == IR_INVALID {
		sema_error(
			position,
			"could not infer enum type, you must provide a type hint or use an enum literal `T.V`",
		)

		return IR_INVALID
	}

	enum_type_id := result_type_id

	enum_type := s.ir.types[enum_type_id]

	if enum_type.tag != .Enum {
		sema_error(
			position,
			"inferred type is not an enum type, it was '%s'",
			type_to_string_temp(s, result_type_id),
		)

		return IR_INVALID
	}

	name := string(s.ast.strings[node.a:][:node.b])

	element_index, element_value := find_enum_element(s, enum_type_id, name, position)

	if element_index == IR_INVALID do return IR_INVALID

	return append_value(s, enum_type_id, .Cast, element_value, 0)
}

analyze_null :: proc(s: ^Sema, result_type_id: Ir_Index, position: Position) -> Ir_Index {
	if result_type_id == IR_INVALID {
		sema_error(position, "null can not be used without a type hint")

		return IR_INVALID
	}

	result_type := s.ir.types[result_type_id]

	if result_type.tag != .Single_Pointer &&
	   result_type.tag != .Multi_Pointer &&
	   result_type.tag != .Slice {
		sema_error(
			position,
			"null's type must be a pointer or a slice, got '%s'",
			type_to_string_temp(s, result_type_id),
		)

		return IR_INVALID
	}

	return append_value(s, result_type_id, .Null, 0, 0)
}

analyze_bool_not :: proc(
	s: ^Sema,
	result_type_id: Ir_Index,
	node: Ast_Node,
	position: Position,
) -> Ir_Index {
	bool_type := intern_type(s, .Bool, 0, 0)

	value := analyze_expr(s, bool_type, node.b)

	if value == IR_INVALID do return IR_INVALID

	if s.ir.values[value].type != bool_type {
		sema_error(
			position,
			"expected a boolean, got '%s'",
			type_to_string_temp(s, s.ir.values[value].type),
		)
		return IR_INVALID
	}

	return append_value(s, bool_type, .Bool_Not, value, 0)
}

analyze_bit_not :: proc(
	s: ^Sema,
	result_type_id: Ir_Index,
	node: Ast_Node,
	position: Position,
) -> Ir_Index {
	if result_type_id != IR_INVALID {
		result_type := s.ir.types[result_type_id]

		if !is_int_type(result_type) {
			sema_error(
				position,
				"did not expect an integer, expected '%s'",
				type_to_string_temp(s, result_type_id),
			)

			return IR_INVALID
		}
	}

	value := analyze_expr(s, result_type_id, node.b)

	if value == IR_INVALID do return IR_INVALID

	if result_type_id != IR_INVALID &&
	   !check_type_compatibility(s, position, s.ir.values[value].type, result_type_id) {
		return IR_INVALID
	}

	value_type_id := s.ir.values[value].type

	value_type := s.ir.types[value_type_id]

	if is_untyped_type(value_type) {
		sema_error(position, "bitwise not can not work on untyped values")

		return IR_INVALID
	}

	if !is_int_type(value_type) {
		sema_error(
			position,
			"expected an integer, got '%s'",
			type_to_string_temp(s, value_type_id),
		)

		return IR_INVALID
	}

	return append_value(s, value_type_id, .Bit_Not, value, 0)
}

analyze_negate :: proc(
	s: ^Sema,
	result_type_id: Ir_Index,
	node: Ast_Node,
	position: Position,
) -> Ir_Index {
	if result_type_id != IR_INVALID {
		result_type := s.ir.types[result_type_id]

		if !is_int_type(result_type) && !is_float_type(result_type) {
			sema_error(
				position,
				"did not expect a number, expected '%s'",
				type_to_string_temp(s, result_type_id),
			)

			return IR_INVALID
		}
	}

	value_id := analyze_expr(s, result_type_id, node.b)

	if value_id == IR_INVALID do return IR_INVALID

	if result_type_id != IR_INVALID &&
	   !check_type_compatibility(s, position, s.ir.values[value_id].type, result_type_id) {
		return IR_INVALID
	}

	value_type_id := s.ir.values[value_id].type

	value_type := s.ir.types[value_type_id]

	if !is_int_type(value_type) && !is_float_type(value_type) {
		sema_error(position, "expected a number, got '%s'", type_to_string_temp(s, value_type_id))

		return IR_INVALID
	}

	if !is_float_type(value_type) && value_type.tag != .Signed_Int {
		sema_error(position, "can not negate an unsigned value")

		return IR_INVALID
	}

	return append_value(s, value_type_id, .Negate, value_id, 0)
}

analyze_reference :: proc(
	s: ^Sema,
	result_type_id: Ir_Index,
	node: Ast_Node,
	position: Position,
) -> Ir_Index {
	target_value_id := analyze_expr(s, IR_INVALID, node.b)

	if target_value_id == IR_INVALID do return IR_INVALID

	target_value := s.ir.values[target_value_id]

	if target_value.tag == .Load {
		pointer_value_id := target_value.a

		pointer_value := s.ir.values[pointer_value_id]

		if result_type_id != IR_INVALID &&
		   s.ir.types[target_value.type].tag == .Array &&
		   s.ir.types[result_type_id].tag == .Multi_Pointer {
			return append_value(
				s,
				intern_type(s, .Multi_Pointer, s.ir.types[target_value.type].a, 0),
				.Cast,
				pointer_value_id,
				0,
			)
		} else {
			return pointer_value_id
		}
	} else {
		sema_error(position, "cannot reference an rvalue")

		return IR_INVALID
	}
}

analyze_dereference :: proc(
	s: ^Sema,
	result_type_id: Ir_Index,
	node: Ast_Node,
	position: Position,
) -> Ir_Index {
	target_value_id := analyze_expr(s, IR_INVALID, node.b)

	if target_value_id == IR_INVALID do return IR_INVALID

	target_value := s.ir.values[target_value_id]

	target_value_type := s.ir.types[target_value.type]

	if target_value_type.tag != .Single_Pointer {
		sema_error(
			position,
			"cannot dereference a value of type '%s', can only dereference a single pointer",
			type_to_string_temp(s, target_value.type),
		)

		return IR_INVALID
	}

	child_type_id := target_value_type.a

	child_type := s.ir.types[child_type_id]

	if child_type.tag == .Function {
		sema_error(position, "cannot dereference a function pointer")

		return IR_INVALID
	}

	if result_type_id != IR_INVALID &&
	   !check_type_compatibility(s, position, child_type_id, result_type_id) {
		return IR_INVALID
	}

	return append_value(s, child_type_id, .Load, target_value_id, 0)
}

perform_arithmetic_operation :: proc(
	s: ^Sema,
	position: Position,
	op_tag: Ir_Value_Tag,
	lhs_id: Ir_Index,
	rhs_id: Ir_Index,
) -> Ir_Index {
	lhs := s.ir.values[lhs_id]
	rhs := s.ir.values[rhs_id]

	lhs_type_id := lhs.type
	rhs_type_id := rhs.type

	lhs_type := s.ir.types[lhs_type_id]
	rhs_type := s.ir.types[rhs_type_id]

	if lhs.tag == .Int && rhs.tag == .Int {
		lhs := extract_int_value(lhs)
		rhs := extract_int_value(rhs)

		result: u64

		#partial switch op_tag {
		case .Add:
			result = lhs + rhs

		case .Sub:
			result = lhs - rhs

		case .Mul:
			result = lhs * rhs

		case .Div:
			result = lhs / rhs

		case .Mod:
			result = lhs % rhs
		}

		return append_int_value(s, lhs_type_id, result)
	} else if lhs.tag == .Float && rhs.tag == .Float {
		lhs := extract_float_value(lhs)
		rhs := extract_float_value(rhs)

		result: f64

		#partial switch op_tag {
		case .Add:
			result = lhs + rhs

		case .Sub:
			result = lhs - rhs

		case .Mul:
			result = lhs * rhs

		case .Div:
			result = lhs / rhs

		case .Mod:
			unreachable()
		}

		return append_float_value(s, lhs_type_id, result)
	} else {
		return append_value(s, lhs_type_id, op_tag, lhs_id, rhs_id)
	}
}

unify_binary_types :: proc(
	s: ^Sema,
	position: Position,
	lhs_id: ^Ir_Index,
	rhs_id: ^Ir_Index,
) -> (
	lhs_type_id: Ir_Index,
	rhs_type_id: Ir_Index,
	ok: bool,
) {
	lhs := s.ir.values[lhs_id^]
	rhs := s.ir.values[rhs_id^]

	lhs_type_id = lhs.type
	rhs_type_id = rhs.type

	lhs_type := s.ir.types[lhs_type_id]
	rhs_type := s.ir.types[rhs_type_id]

	if is_untyped_type(lhs_type) && !is_untyped_type(rhs_type) {
		if !can_cast_untyped_value(s, position, lhs_id^, rhs_type_id) do return {}, {}, false

		lhs.type = rhs_type_id

		lhs_id^ = append_value(s, rhs_type_id, .Cast, lhs_id^, 0)

		return rhs_type_id, rhs_type_id, true
	} else if is_untyped_type(rhs_type) && !is_untyped_type(lhs_type) {
		if !can_cast_untyped_value(s, position, rhs_id^, lhs_type_id) do return {}, {}, false

		rhs.type = lhs_type_id

		rhs_id^ = append_value(s, lhs_type_id, .Cast, rhs_id^, 0)

		return lhs_type_id, lhs_type_id, true
	} else if is_untyped_type(lhs_type) && is_untyped_type(rhs_type) {
		if lhs_type.tag == .Untyped_Float || rhs_type.tag == .Untyped_Float {
			uf := intern_type(s, .Untyped_Float, 0, 0)

			if lhs.tag == .Int {
				lhs_id^ = append_float_value(s, uf, f64(extract_int_value(lhs)))
			}

			if rhs.tag == .Int {
				rhs_id^ = append_float_value(s, uf, f64(extract_int_value(rhs)))
			}

			return uf, uf, true
		}

		return lhs_type_id, rhs_type_id, true
	}

	return lhs_type_id, rhs_type_id, true
}

analyze_arithmetic_operation :: proc(
	s: ^Sema,
	result_type_id: Ir_Index,
	node: Ast_Node,
	position: Position,
	op_tag: Ir_Value_Tag,
) -> Ir_Index {
	first_type_hint := IR_INVALID

	if result_type_id != IR_INVALID &&
	   (is_int_type(s.ir.types[result_type_id]) || is_float_type(s.ir.types[result_type_id])) {
		first_type_hint = result_type_id
	}

	lhs_id := analyze_expr(s, first_type_hint, node.a)

	if lhs_id == IR_INVALID do return IR_INVALID

	rhs_id := analyze_expr(s, s.ir.values[lhs_id].type, node.b)

	if rhs_id == IR_INVALID do return IR_INVALID

	lhs_type_id, rhs_type_id, ok := unify_binary_types(s, position, &lhs_id, &rhs_id)

	if !ok do return IR_INVALID

	if !check_type_compatibility(s, position, rhs_type_id, lhs_type_id) do return IR_INVALID

	lhs_type := s.ir.types[lhs_type_id]
	rhs_type := s.ir.types[rhs_type_id]

	if !is_int_type(lhs_type) && !is_float_type(lhs_type) {
		sema_error(position, "expected a number, got '%s'", type_to_string_temp(s, lhs_type_id))

		return IR_INVALID
	}

	if !is_int_type(rhs_type) && !is_float_type(rhs_type) {
		sema_error(position, "expected a number, got '%s'", type_to_string_temp(s, rhs_type_id))

		return IR_INVALID
	}

	if op_tag == .Mod && (is_float_type(lhs_type) || is_float_type(rhs_type)) {
		sema_error(position, "operation '%%' can only performed on integers")

		return IR_INVALID
	}

	return perform_arithmetic_operation(s, position, op_tag, lhs_id, rhs_id)
}

analyze_bitwise_operation :: proc(
	s: ^Sema,
	result_type_id: Ir_Index,
	node: Ast_Node,
	position: Position,
	op_tag: Ir_Value_Tag,
) -> Ir_Index {
	first_type_hint := IR_INVALID

	if result_type_id != IR_INVALID && is_int_type(s.ir.types[result_type_id]) {
		first_type_hint = result_type_id
	}

	lhs_id := analyze_expr(s, first_type_hint, node.a)

	if lhs_id == IR_INVALID do return IR_INVALID

	rhs_id := analyze_expr(s, s.ir.values[lhs_id].type, node.b)

	if rhs_id == IR_INVALID do return IR_INVALID

	lhs_type_id, rhs_type_id, ok := unify_binary_types(s, position, &lhs_id, &rhs_id)

	if !ok do return IR_INVALID

	if !check_type_compatibility(s, position, rhs_type_id, lhs_type_id) do return IR_INVALID

	lhs_type := s.ir.types[lhs_type_id]
	rhs_type := s.ir.types[rhs_type_id]

	if !is_int_type(lhs_type) {
		sema_error(position, "expected an integer, got '%s'", type_to_string_temp(s, lhs_type_id))

		return IR_INVALID
	}

	if !is_int_type(rhs_type) {
		sema_error(position, "expected an integer, got '%s'", type_to_string_temp(s, rhs_type_id))

		return IR_INVALID
	}

	return append_value(s, lhs_type_id, op_tag, lhs_id, rhs_id)
}

analyze_equality_operation :: proc(
	s: ^Sema,
	result_type_id: Ir_Index,
	node: Ast_Node,
	position: Position,
	op_tag: Ir_Value_Tag,
) -> Ir_Index {
	bool_type := intern_type(s, .Bool, 0, 0)

	lhs_id := analyze_expr(s, IR_INVALID, node.a)

	if lhs_id == IR_INVALID do return IR_INVALID

	rhs_id := analyze_expr(s, s.ir.values[lhs_id].type, node.b)

	if rhs_id == IR_INVALID do return IR_INVALID

	lhs_type_id, rhs_type_id, ok := unify_binary_types(s, position, &lhs_id, &rhs_id)

	if !ok do return IR_INVALID

	lhs_type := s.ir.types[lhs_type_id]
	rhs_type := s.ir.types[rhs_type_id]

	can_perform_equality :: proc(type: Ir_Type) -> bool {
		switch (type.tag) {
		case .Unsigned_Int,
		     .Signed_Int,
		     .Enum,
		     .Untyped_Int,
		     .Untyped_Float,
		     .Float,
		     .Bool,
		     .Single_Pointer,
		     .Multi_Pointer:
			return true

		case .Struct, .Slice, .Array, .Type, .Function, .Void:
			return false

		case:
			return false
		}
	}

	if !can_perform_equality(lhs_type) {
		sema_error(
			position,
			"can not perform equality operation on '%s' value",
			type_to_string_temp(s, lhs_type_id),
		)

		return IR_INVALID
	}

	if !can_perform_equality(rhs_type) {
		sema_error(
			position,
			"can not perform equality operation on '%s' value",
			type_to_string_temp(s, rhs_type_id),
		)

		return IR_INVALID
	}

	return append_value(s, bool_type, op_tag, lhs_id, rhs_id)
}

analyze_ordering_operation :: proc(
	s: ^Sema,
	result_type_id: Ir_Index,
	node: Ast_Node,
	position: Position,
	op_tag: Ir_Value_Tag,
) -> Ir_Index {
	bool_type := intern_type(s, .Bool, 0, 0)

	lhs_id := analyze_expr(s, IR_INVALID, node.a)

	if lhs_id == IR_INVALID do return IR_INVALID

	rhs_id := analyze_expr(s, s.ir.values[lhs_id].type, node.b)

	if rhs_id == IR_INVALID do return IR_INVALID

	lhs_type_id, rhs_type_id, ok := unify_binary_types(s, position, &lhs_id, &rhs_id)

	if !ok do return IR_INVALID

	lhs_type := s.ir.types[lhs_type_id]
	rhs_type := s.ir.types[rhs_type_id]

	if !is_int_type(lhs_type) && !is_float_type(lhs_type) {
		sema_error(position, "expected a number, got '%s'", type_to_string_temp(s, lhs_type_id))

		return IR_INVALID
	}

	if !is_int_type(rhs_type) && !is_float_type(rhs_type) {
		sema_error(position, "expected a number, got '%s'", type_to_string_temp(s, rhs_type_id))

		return IR_INVALID
	}

	return append_value(s, bool_type, op_tag, lhs_id, rhs_id)
}

analyze_primitive_type :: proc(
	s: ^Sema,
	result_type_id: Ir_Index,
	position: Position,
	tag: Ir_Type_Tag,
	a: Ir_Index = 0,
	b: Ir_Index = 0,
) -> Ir_Index {
	type_meta := intern_type(s, .Type, 0, 0)

	return append_value(s, type_meta, .Type, intern_type(s, tag, a, b), 0)
}

analyze_pointer_type :: proc(
	s: ^Sema,
	result_type_id: Ir_Index,
	node: Ast_Node,
	position: Position,
	type_tag: Ir_Type_Tag,
) -> Ir_Index {
	type_meta := intern_type(s, .Type, 0, 0)

	child_type_value := analyze_expr(s, type_meta, node.a)

	if child_type_value == IR_INVALID do return IR_INVALID

	if s.ir.values[child_type_value].type != type_meta {
		sema_error(
			position,
			"expected a type, got '%s'",
			type_to_string_temp(s, s.ir.values[child_type_value].type),
		)
		return IR_INVALID
	}

	assert(s.ir.values[child_type_value].tag == .Type)

	child_type_id := s.ir.values[child_type_value].a

	return append_value(s, type_meta, .Type, intern_type(s, type_tag, child_type_id, 0), 0)
}

analyze_array_type :: proc(
	s: ^Sema,
	result_type_id: Ir_Index,
	node: Ast_Node,
	position: Position,
) -> Ir_Index {
	type_meta := intern_type(s, .Type, 0, 0)

	u32_type_id := intern_type(s, .Unsigned_Int, 32, 0)

	length_value := analyze_expr(s, u32_type_id, node.b)

	if length_value == IR_INVALID do return IR_INVALID

	if s.ir.values[length_value].type != u32_type_id {
		sema_error(
			position,
			"expected a 'u32' for the length, got '%s'",
			type_to_string_temp(s, s.ir.values[length_value].type),
		)
		return IR_INVALID
	}

	assert(s.ir.values[length_value].tag == .Int)

	length := extract_int_value(s.ir.values[length_value])

	child_type_value := analyze_expr(s, type_meta, node.a)

	if child_type_value == IR_INVALID do return IR_INVALID

	if s.ir.values[child_type_value].type != type_meta {
		sema_error(
			position,
			"expected a type, got '%s'",
			type_to_string_temp(s, s.ir.values[child_type_value].type),
		)
		return IR_INVALID
	}

	assert(s.ir.values[child_type_value].tag == .Type)

	child_type_id := s.ir.values[child_type_value].a

	return append_value(
		s,
		type_meta,
		.Type,
		intern_type(s, .Array, child_type_id, Ir_Index(length)),
		0,
	)
}

analyze_struct_type :: proc(
	s: ^Sema,
	result_type_id: Ir_Index,
	node: Ast_Node,
	position: Position,
	name: Maybe(string),
) -> Ir_Index {
	type_meta := intern_type(s, .Type, 0, 0)

	name_id := IR_INVALID

	if name != nil {
		name_id = Ir_Index(len(s.ir.names))

		append(&s.ir.names, name.(string))
	}

	fields := make([dynamic]Ir_Index)

	defer delete(fields)

	ast_fields_base := node.a
	ast_fields_count := node.b

	for i in 0 ..< ast_fields_count {
		ast_field_name := s.ast.nodes[s.ast.extra[ast_fields_base + i * 2]]
		ast_field_type := s.ast.extra[ast_fields_base + 1 + i * 2]
		ast_field_type_position := s.ast.positions[ast_field_type]

		field_name := string(s.ast.strings[ast_field_name.a:][:ast_field_name.b])
		field_name_id := len(s.ir.names)

		append(&s.ir.names, field_name)

		field_type_value := analyze_expr(s, type_meta, ast_field_type)

		if field_type_value == IR_INVALID do return IR_INVALID

		if s.ir.values[field_type_value].type != type_meta {
			sema_error(
				ast_field_type_position,
				"expected a type, got '%s'",
				type_to_string_temp(s, s.ir.values[field_type_value].type),
			)

			return IR_INVALID
		}

		field_type := s.ir.values[field_type_value].a

		append(&fields, Ir_Index(field_name_id), field_type)
	}

	fields_base := Ir_Index(len(s.ir.extra))

	append(&s.ir.extra, ..fields[:])

	b := Ir_Index(len(s.ir.extra))

	append(&s.ir.extra, fields_base, Ir_Index(ast_fields_count))

	i := Ir_Index(len(s.ir.types))

	append(&s.ir.types, Ir_Type{tag = .Struct, a = name_id, b = b})

	return append_value(s, type_meta, .Type, i, 0)
}

evaluate_integer :: proc(s: ^Sema, value_id: Ir_Index) -> i64 {
	value := s.ir.values[value_id]

	#partial switch value.tag {
	case .Int:
		return i64(extract_int_value(value))

	case .Negate:
		return -evaluate_integer(s, value.a)

	case .Bit_Not:
		return ~evaluate_integer(s, value.a)

	case .Add:
		lhs := evaluate_integer(s, value.a)
		rhs := evaluate_integer(s, value.b)
		return lhs + rhs

	case .Sub:
		lhs := evaluate_integer(s, value.a)
		rhs := evaluate_integer(s, value.b)
		return lhs - rhs

	case .Mod:
		lhs := evaluate_integer(s, value.a)
		rhs := evaluate_integer(s, value.b)
		return lhs * rhs

	case .Mul:
		lhs := evaluate_integer(s, value.a)
		rhs := evaluate_integer(s, value.b)
		return lhs * rhs

	case .Div:
		lhs := evaluate_integer(s, value.a)
		rhs := evaluate_integer(s, value.b)
		return lhs / rhs

	case .Bit_Or:
		lhs := evaluate_integer(s, value.a)
		rhs := evaluate_integer(s, value.b)
		return lhs | rhs

	case .Bit_Xor:
		lhs := evaluate_integer(s, value.a)
		rhs := evaluate_integer(s, value.b)
		return lhs ~ rhs

	case .Bit_And:
		lhs := evaluate_integer(s, value.a)
		rhs := evaluate_integer(s, value.b)
		return lhs & rhs

	case .Bit_Shl:
		lhs := evaluate_integer(s, value.a)
		rhs := evaluate_integer(s, value.b)
		return lhs << u64(rhs)

	case .Bit_Shr:
		lhs := evaluate_integer(s, value.a)
		rhs := evaluate_integer(s, value.b)
		return lhs >> u64(rhs)

	case:
		unreachable()
	}
}

make_int_type_in_range :: proc(s: ^Sema, min_index: i64, max_index: i64) -> Ir_Index {
	assert(min_index <= max_index)

	signed := min_index < 0
	bits: u32

	if signed {
		switch {
		case min_index >= i64(min(i8)) && max_index <= i64(max(i8)):
			bits = 8
		case min_index >= i64(min(i16)) && max_index <= i64(max(i16)):
			bits = 16
		case min_index >= i64(min(i32)) && max_index <= i64(max(i32)):
			bits = 32
		case:
			bits = 64
		}
	} else {
		switch {
		case max_index <= i64(max(u8)):
			bits = 8
		case max_index <= i64(max(u16)):
			bits = 16
		case max_index <= i64(max(u32)):
			bits = 32
		case:
			bits = 64
		}
	}

	return intern_type(s, signed ? .Signed_Int : .Unsigned_Int, Ir_Index(bits), 0)
}

analyze_enum_type :: proc(
	s: ^Sema,
	result_type_id: Ir_Index,
	node: Ast_Node,
	position: Position,
	name: Maybe(string),
) -> Ir_Index {
	type_meta := intern_type(s, .Type, 0, 0)

	untyped_int := intern_type(s, .Untyped_Int, 0, 0)

	name_id := IR_INVALID

	if name != nil {
		name_id = Ir_Index(len(s.ir.names))

		append(&s.ir.names, name.(string))
	}

	fields := make([dynamic]Ir_Index)

	defer delete(fields)

	ast_fields_base := node.a
	ast_fields_count := node.b

	last_index: i64 = 0

	max_index: i64 = 0
	min_index: i64 = 0

	for i in 0 ..< ast_fields_count {
		ast_field_name := s.ast.nodes[s.ast.extra[ast_fields_base + i * 2]]
		ast_field_value := s.ast.extra[ast_fields_base + 1 + i * 2]

		field_value_id := IR_INVALID

		if ast_field_value != AST_INVALID {
			ast_field_value_position := s.ast.positions[ast_field_value]

			field_value_id = analyze_expr(s, IR_INVALID, ast_field_value)

			if field_value_id == IR_INVALID do return IR_INVALID

			field_type_id := s.ir.values[field_value_id].type

			field_type := s.ir.types[field_type_id]

			if !is_int_type(field_type) {
				sema_error(
					ast_field_value_position,
					"enum fields must be integers, got a field of type '%s'",
					type_to_string_temp(s, field_type_id),
				)

				return IR_INVALID
			}

			if !is_const_value(s, field_value_id) {
				sema_error(ast_field_value_position, "enum fields must be compile-time known")

				return IR_INVALID
			}

			last_index = evaluate_integer(s, field_value_id)
		} else {
			last_index += 1

			field_value_id = append_int_value(s, untyped_int, u64(abs(last_index)))

			if last_index < 0 {
				field_value_id = append_value(s, untyped_int, .Negate, field_value_id, 0)
			}
		}

		if last_index > max_index {
			max_index = last_index
		}

		if last_index < min_index {
			min_index = last_index
		}

		field_name := string(s.ast.strings[ast_field_name.a:][:ast_field_name.b])
		field_name_id := len(s.ir.names)

		append(&s.ir.names, field_name)

		append(&fields, Ir_Index(field_name_id), field_value_id)
	}

	backing_type := make_int_type_in_range(s, min_index, max_index)

	fields_base := Ir_Index(len(s.ir.extra))

	append(&s.ir.extra, ..fields[:])

	b := Ir_Index(len(s.ir.extra))


	append(&s.ir.extra, backing_type, fields_base, Ir_Index(ast_fields_count))

	i := Ir_Index(len(s.ir.types))

	append(&s.ir.types, Ir_Type{tag = .Enum, a = name_id, b = b})

	return append_value(s, type_meta, .Type, i, 0)
}

analyze_function_type :: proc(
	s: ^Sema,
	result_type_id: Ir_Index,
	node: Ast_Node,
	position: Position,
) -> Ir_Index {
	type_meta := intern_type(s, .Type, 0, 0)

	parameters_node := s.ast.nodes[node.a]

	parameter_nodes_base := parameters_node.a
	parameter_nodes_count := parameters_node.b

	parameter_types := make([dynamic]Ir_Index)

	defer delete(parameter_types)

	if parameters_node.tag == .Function_Named_Parameters {
		seen := make(map[string]Position)

		defer delete(seen)

		for i in 0 ..< parameter_nodes_count {
			parameter_name_node_id := s.ast.extra[parameter_nodes_base + i * 2]

			parameter_name_node := s.ast.nodes[parameter_name_node_id]
			parameter_name_position := s.ast.positions[parameter_name_node_id]

			parameter_name := string(s.ast.strings[parameter_name_node.a:][:parameter_name_node.b])

			if existing_position, ok := seen[parameter_name]; ok {
				sema_redeclaration_error(
					parameter_name_position,
					existing_position,
					parameter_name,
				)

				return IR_INVALID
			} else {
				seen[parameter_name] = parameter_name_position
			}

			parameter_type_node_id := s.ast.extra[parameter_nodes_base + i * 2 + 1]

			parameter_type_value := analyze_expr(s, type_meta, parameter_type_node_id)

			if parameter_type_value == IR_INVALID do return IR_INVALID

			if s.ir.values[parameter_type_value].type != type_meta {
				sema_error(
					parameter_name_position,
					"expected a type, got '%s'",
					type_to_string_temp(s, s.ir.values[parameter_type_value].type),
				)
				return IR_INVALID
			}

			append(&parameter_types, unchecked_value_as_type(s, parameter_type_value))
		}
	} else {
		for i in 0 ..< parameter_nodes_count {
			parameter_type_value := analyze_expr(
				s,
				type_meta,
				s.ast.extra[parameter_nodes_base + i],
			)

			if parameter_type_value == IR_INVALID do return IR_INVALID

			append(&parameter_types, unchecked_value_as_type(s, parameter_type_value))
		}
	}

	parameters_index := len(s.ir.extra)

	append(&s.ir.extra, Ir_Index(len(parameter_types)))
	append(&s.ir.extra, ..parameter_types[:])

	return_type_value := analyze_expr(s, type_meta, node.b)

	if return_type_value == IR_INVALID do return IR_INVALID

	if s.ir.values[return_type_value].type != type_meta {
		sema_error(
			position,
			"expected a type, got '%s'",
			type_to_string_temp(s, s.ir.values[return_type_value].type),
		)
		return IR_INVALID
	}

	function_type := intern_type(
		s,
		.Function,
		Ir_Index(parameters_index),
		unchecked_value_as_type(s, return_type_value),
	)

	return append_value(s, type_meta, .Type, function_type, 0)
}

perform_explicit_polymorphism :: proc(
	s: ^Sema,
	position: Position,
	generic_function: Ir_Value,
	explicit_arguments: []Ir_Index,
) -> Ir_Index {
	function_node := s.ast.nodes[generic_function.a]
	generic_parameters_node := s.ast.nodes[generic_function.b]

	generic_parameters_base := u32(generic_parameters_node.a)
	generic_parameters_count := u32(generic_parameters_node.b)

	if generic_parameters_count != u32(len(explicit_arguments)) {
		sema_error(
			position,
			"generic function has %v generic parameters, but %v were provided",
			generic_parameters_count,
			len(explicit_arguments),
		)

		return IR_INVALID
	}

	generic_parameters_map := make(map[string]Ir_Index)

	defer delete(generic_parameters_map)

	for i in 0 ..< generic_parameters_count {
		generic_parameter_node_id := s.ast.extra[generic_parameters_base + i]

		generic_parameter_node := s.ast.nodes[generic_parameter_node_id]

		generic_parameter := string(
			s.ast.strings[generic_parameter_node.a:][:generic_parameter_node.b],
		)

		generic_parameters_map[generic_parameter] = explicit_arguments[i]
	}

	return analyze_function(
		s,
		IR_INVALID,
		function_node,
		position,
		nil,
		nil,
		generic_parameters_map,
	)
}

analyze_subscript :: proc(
	s: ^Sema,
	result_type_id: Ir_Index,
	node: Ast_Node,
	position: Position,
) -> Ir_Index {
	target_value_id := analyze_expr(s, IR_INVALID, node.a)
	if target_value_id == IR_INVALID do return IR_INVALID

	target_value := s.ir.values[target_value_id]
	target_value_type_id := target_value.type
	target_value_type := s.ir.types[target_value_type_id]

	index_value_id := analyze_expr(s, IR_INVALID, node.b)
	if index_value_id == IR_INVALID do return IR_INVALID
	index_value := s.ir.values[index_value_id]
	index_value_type_id := index_value.type
	index_value_type := s.ir.types[index_value_type_id]

	if target_value.tag == .Generic_Function {
		if index_value.tag != .Type {
			sema_error(
				position,
				"can not use a value of type '%s' as an explicit generic argument",
				type_to_string_temp(s, index_value_type_id),
			)

			return IR_INVALID
		}

		return perform_explicit_polymorphism(s, position, target_value, []Ir_Index{index_value.a})
	}

	if !is_int_type(index_value_type) {
		sema_error(
			position,
			"can not use a value of type '%s' as an index",
			type_to_string_temp(s, index_value_type_id),
		)

		return IR_INVALID
	}

	if target_value.tag == .String && index_value.tag == .Int {
		index := extract_int_value(index_value)

		target_string := extract_string_value(s, target_value)

		if index > u64(len(target_string)) {
			sema_error(position, "'%v' is more than the string's length", index)

			return IR_INVALID
		} else if index == u64(len(target_string)) {
			sema_error(
				position,
				"'%v' is equal to the string's length, subscripting is zero-based",
				index,
			)
			return IR_INVALID
		}

		return append_int_value(s, intern_type(s, .Unsigned_Int, 8, 0), u64(target_string[index]))
	} else if target_value_type.tag == .Slice {
		child_type_id := target_value_type.a

		slice_ptr := append_value(
			s,
			intern_type(s, .Multi_Pointer, child_type_id, 0),
			.Get_Slice_Ptr,
			target_value_id,
			0,
		)

		element_ptr := append_value(
			s,
			intern_type(s, .Single_Pointer, child_type_id, 0),
			.Get_Element_Ptr,
			slice_ptr,
			index_value_id,
		)

		return append_value(s, child_type_id, .Load, element_ptr, 0)
	} else if target_value_type.tag == .Multi_Pointer {
		child_type_id := target_value_type.a

		element_ptr := append_value(
			s,
			intern_type(s, .Single_Pointer, child_type_id, 0),
			.Get_Element_Ptr,
			target_value_id,
			index_value_id,
		)

		return append_value(s, child_type_id, .Load, element_ptr, 0)
	} else if target_value_type.tag == .Array {
		if target_value.tag == .Load {
			child_type_id := target_value_type.a

			element_ptr := append_value(
				s,
				intern_type(s, .Single_Pointer, child_type_id, 0),
				.Get_Element_Ptr,
				target_value.a,
				index_value_id,
			)

			return append_value(s, child_type_id, .Load, element_ptr, 0)
		} else {
			child_type_id := target_value_type.a

			return append_value(
				s,
				child_type_id,
				.Get_Array_Element,
				target_value_id,
				index_value_id,
			)
		}
	} else {
		sema_error(
			position,
			"can not subscript a value of type '%s'",
			type_to_string_temp(s, target_value_type_id),
		)

		return IR_INVALID
	}
}

analyze_multi_subscript :: proc(
	s: ^Sema,
	result_type_id: Ir_Index,
	node: Ast_Node,
	position: Position,
) -> Ir_Index {
	target_value_id := analyze_expr(s, IR_INVALID, node.a)
	if target_value_id == IR_INVALID do return IR_INVALID

	target_value := s.ir.values[target_value_id]
	target_value_type_id := target_value.type
	target_value_type := s.ir.types[target_value_type_id]

	indices_base := s.ast.extra[node.b]
	indices_count := s.ast.extra[node.b + 1]

	indices := s.ast.extra[indices_base:][:indices_count]

	if target_value.tag != .Generic_Function {
		sema_error(
			position,
			"multi-subscript currently works only on generic functions, not '%s' values",
			type_to_string_temp(s, target_value_type_id),
		)

		return IR_INVALID
	}

	types := make([dynamic]Ir_Index)

	defer delete(types)

	for i in indices {
		index_value_id := analyze_expr(s, IR_INVALID, i)

		if index_value_id == IR_INVALID do return IR_INVALID

		index_value := s.ir.values[index_value_id]

		if index_value.tag != .Type {
			sema_error(
				position,
				"can not use a value of type '%s' as an explicit generic argument",
				type_to_string_temp(s, index_value.type),
			)

			return IR_INVALID
		}

		append(&types, index_value.a)
	}

	return perform_explicit_polymorphism(s, position, target_value, types[:])
}

find_struct_element :: proc(
	s: ^Sema,
	target_value_type_id: Ir_Index,
	field: string,
	position: Position,
) -> (
	element_index: Ir_Index,
	element_type: Ir_Index,
) {
	target_value_type := s.ir.types[target_value_type_id]

	fields_base := s.ir.extra[target_value_type.b]
	fields_count := s.ir.extra[target_value_type.b + 1]

	for i in 0 ..< fields_count {
		name_id := s.ir.extra[fields_base + i * 2]
		name := s.ir.names[name_id]

		type := s.ir.extra[fields_base + 1 + i * 2]

		if field == name {
			element_index = i
			element_type = type

			break
		}
	}

	if element_index == IR_INVALID {
		sema_error(
			position,
			"'%s' is not a field in %s",
			field,
			type_to_string_temp(s, target_value_type_id),
		)
	}

	return
}

find_enum_element :: proc(
	s: ^Sema,
	enum_type_id: Ir_Index,
	field: string,
	position: Position,
) -> (
	element_index: Ir_Index,
	element_value: Ir_Index,
) {
	enum_type := s.ir.types[enum_type_id]

	fields_base := s.ir.extra[enum_type.b + 1]
	fields_count := s.ir.extra[enum_type.b + 2]

	for i in 0 ..< fields_count {
		name_id := s.ir.extra[fields_base + i * 2]
		name := s.ir.names[name_id]

		value := s.ir.extra[fields_base + 1 + i * 2]

		if field == name {
			element_index = i
			element_value = value

			break
		}
	}

	if element_index == IR_INVALID {
		sema_error(
			position,
			"'%s' is not a field in %s",
			field,
			type_to_string_temp(s, enum_type_id),
		)
	}

	return
}

analyze_field_access :: proc(
	s: ^Sema,
	result_type_id: Ir_Index,
	node: Ast_Node,
	position: Position,
) -> Ir_Index {
	target_value_id := analyze_expr(s, IR_INVALID, node.a)
	if target_value_id == IR_INVALID do return IR_INVALID

	target_value := s.ir.values[target_value_id]
	target_type_id := target_value.type
	target_type := s.ir.types[target_type_id]

	identifier := s.ast.nodes[node.b]

	assert(identifier.tag == .Identifier)

	field := string(s.ast.strings[identifier.a:][:identifier.b])

	if target_type.tag == .Single_Pointer {
		child_type_id := target_type.a
		child_type := s.ir.types[child_type_id]

		if child_type.tag == .Struct {
			return analyze_struct_field_access(s, position, target_value_id, child_type_id, field)
		} else if child_type.tag == .Slice || child_type.tag == .Array {
			target_value_id = append_value(s, child_type_id, .Load, target_value_id, 0)
			target_type_id = child_type_id
			target_type = child_type
		} else {
			sema_error(
				position,
				"'%s' doesn't support field accessing",
				type_to_string_temp(s, target_type_id),
			)
			return IR_INVALID
		}
	} else if target_value.tag == .Load && target_type.tag == .Struct {
		return analyze_struct_field_access(s, position, target_value.a, target_type_id, field)
	}

	if target_type.tag == .Slice {
		switch field {
		case "len":
			return append_value(
				s,
				intern_type(s, .Signed_Int, 64, 0),
				.Get_Slice_Len,
				target_value_id,
				0,
			)
		case "ptr":
			return append_value(
				s,
				intern_type(s, .Multi_Pointer, target_type.a, 0),
				.Get_Slice_Ptr,
				target_value_id,
				0,
			)
		case:
			sema_error(
				position,
				"'%s' has only two fields: len and ptr",
				type_to_string_temp(s, target_type_id),
			)
			return IR_INVALID
		}
	} else if target_type.tag == .Array {
		switch field {
		case "len":
			return append_int_value(s, intern_type(s, .Signed_Int, 64, 0), u64(target_type.b))
		case:
			sema_error(
				position,
				"'%s' has only one field: len",
				type_to_string_temp(s, target_type_id),
			)

			return IR_INVALID
		}
	} else if target_type.tag == .Struct {
		element_index, element_type := find_struct_element(s, target_type_id, field, position)

		if element_index == IR_INVALID do return IR_INVALID

		return append_value(s, element_type, .Get_Struct_Field, target_value_id, element_index)
	} else if target_type.tag == .Type && s.ir.types[target_value.a].tag == .Enum {
		element_index, element_value := find_enum_element(s, target_value.a, field, position)

		if element_index == IR_INVALID do return IR_INVALID

		return append_value(s, target_value.a, .Cast, element_value, 0)
	} else {
		sema_error(
			position,
			"'%s' doesn't support field accessing",
			type_to_string_temp(s, target_type_id),
		)
		return IR_INVALID
	}
}

analyze_struct_field_access :: proc(
	s: ^Sema,
	position: Position,
	struct_pointer_id: Ir_Index,
	struct_type_id: Ir_Index,
	field: string,
) -> Ir_Index {
	element_index, element_type := find_struct_element(s, struct_type_id, field, position)
	if element_index == IR_INVALID do return IR_INVALID

	index_type := intern_type(s, .Unsigned_Int, 64, 0)
	index_value := append_int_value(s, index_type, u64(element_index))
	field_pointer_type := intern_type(s, .Single_Pointer, element_type, 0)
	field_pointer := append_value(
		s,
		field_pointer_type,
		.Get_Element_Ptr,
		struct_pointer_id,
		index_value,
	)

	return append_value(s, element_type, .Load, field_pointer, 0)
}

perform_implicit_polymorphism :: proc(
	s: ^Sema,
	generic_parameters: ^map[string]Ir_Index,
	type_node: Ast_Node,
	argument_type_id: Ir_Index,
	position: Position,
) -> bool {
	argument_type := s.ir.types[argument_type_id]

	#partial switch (type_node.tag) {
	case .Identifier:
		name := string(s.ast.strings[type_node.a:][:type_node.b])

		if name in generic_parameters {
			inferred_type, already_inferred := generic_parameters[name]

			if already_inferred && inferred_type != IR_INVALID {
				inferred_type_value := s.ir.types[inferred_type]

				if is_untyped_type(inferred_type_value) && !is_untyped_type(argument_type) {
					generic_parameters[name] = argument_type_id
				} else if !is_untyped_type(inferred_type_value) && is_untyped_type(argument_type) {
					// Preserve the concrete inference rather than replacing it with an untyped literal.
				} else if inferred_type != argument_type_id {
					// Conflicting types use the first inferred type.
				}
			} else {
				generic_parameters[name] = argument_type_id
			}
		}

	case .Single_Pointer_Type:
		if argument_type.tag != .Single_Pointer do return true

		child_type_node := s.ast.nodes[type_node.a]
		return perform_implicit_polymorphism(
			s,
			generic_parameters,
			child_type_node,
			argument_type.a,
			position,
		)

	case .Multi_Pointer_Type:
		if argument_type.tag != .Multi_Pointer do return true

		child_type_node := s.ast.nodes[type_node.a]
		return perform_implicit_polymorphism(
			s,
			generic_parameters,
			child_type_node,
			argument_type.a,
			position,
		)

	case .Slice_Type:
		if argument_type.tag != .Slice do return true

		child_type_node := s.ast.nodes[type_node.a]
		return perform_implicit_polymorphism(
			s,
			generic_parameters,
			child_type_node,
			argument_type.a,
			position,
		)

	case .Array_Type:
		if argument_type.tag != .Array do return true

		u32_type_id := intern_type(s, .Unsigned_Int, 32, 0)
		len_value_id := analyze_expr(s, u32_type_id, type_node.b)
		if len_value_id == IR_INVALID do return false

		if s.ir.values[len_value_id].type != u32_type_id {
			sema_error(
				position,
				"expected a 'u32' for the length, got '%s'",
				type_to_string_temp(s, s.ir.values[len_value_id].type),
			)
			return false
		}

		len_value := s.ir.values[len_value_id]
		if len_value.tag != .Int do return true

		count := extract_int_value(len_value)
		if u64(argument_type.b) != count do return true

		child_type_node := s.ast.nodes[type_node.a]
		return perform_implicit_polymorphism(
			s,
			generic_parameters,
			child_type_node,
			argument_type.a,
			position,
		)

	case .Function_Type:
		function_type_id := argument_type_id

		if argument_type.tag == .Single_Pointer {
			function_type_id = argument_type.a
			argument_type = s.ir.types[function_type_id]
		}

		if argument_type.tag != .Function do return true

		parameter_nodes := s.ast.nodes[type_node.a]
		argument_parameter_count := u32(s.ir.extra[argument_type.a])
		if u32(parameter_nodes.b) != argument_parameter_count do return true

		if parameter_nodes.tag == .Function_Named_Parameters {
			for i in 0 ..< argument_parameter_count {
				parameter_type_node_id := s.ast.extra[parameter_nodes.a + Ast_Index(i * 2 + 1)]
				argument_parameter_type_id := s.ir.extra[argument_type.a + 1 + Ir_Index(i)]

				if !perform_implicit_polymorphism(
					s,
					generic_parameters,
					s.ast.nodes[parameter_type_node_id],
					argument_parameter_type_id,
					position,
				) {
					return false
				}
			}
		} else {
			for i in 0 ..< argument_parameter_count {
				parameter_type_node_id := s.ast.extra[parameter_nodes.a + Ast_Index(i)]
				argument_parameter_type_id := s.ir.extra[argument_type.a + 1 + Ir_Index(i)]

				if !perform_implicit_polymorphism(
					s,
					generic_parameters,
					s.ast.nodes[parameter_type_node_id],
					argument_parameter_type_id,
					position,
				) {
					return false
				}
			}
		}

		return perform_implicit_polymorphism(
			s,
			generic_parameters,
			s.ast.nodes[type_node.b],
			argument_type.b,
			position,
		)
	}

	return true
}

analyze_call :: proc(
	s: ^Sema,
	result_type_id: Ir_Index,
	node: Ast_Node,
	position: Position,
) -> Ir_Index {
	callee_value_id := analyze_expr(s, IR_INVALID, node.a)
	if callee_value_id == IR_INVALID do return IR_INVALID

	callee_value := s.ir.values[callee_value_id]
	callee_type_id := callee_value.type
	callee_type := s.ir.types[callee_type_id]

	call_arguments_node := s.ast.nodes[node.b]

	call_arguments_base := call_arguments_node.a
	call_arguments_count := u32(call_arguments_node.b)

	call_arguments := make([dynamic]Ir_Index)

	defer delete(call_arguments)

	if callee_value.tag == .Type {
		if call_arguments_count == 0 {
			sema_error(position, "type casting requires an argument, but nothing was provided")

			return IR_INVALID
		}

		if call_arguments_count > 1 {
			sema_error(
				position,
				"type casting takes only one argument, got %v",
				call_arguments_count,
			)

			return IR_INVALID
		}

		type_id := callee_value.a

		target := analyze_expr(s, type_id, s.ast.extra[call_arguments_base])

		if target == IR_INVALID do return IR_INVALID

		target_type_id := s.ir.values[target].type

		if target_type_id != type_id {
			cannot_cast := false

			switch s.ir.types[target_type_id].tag {
			case .Unsigned_Int:
				cannot_cast = s.ir.types[type_id].tag == .Bool

			case .Single_Pointer, .Multi_Pointer:
				cannot_cast =
					s.ir.types[type_id].tag != .Single_Pointer &&
					s.ir.types[type_id].tag != .Multi_Pointer &&
					s.ir.types[type_id].tag != .Unsigned_Int

			case .Bool:
				cannot_cast =
					s.ir.types[type_id].tag == .Single_Pointer ||
					s.ir.types[type_id].tag == .Multi_Pointer

			case .Signed_Int, .Float:
				cannot_cast =
					s.ir.types[type_id].tag == .Single_Pointer ||
					s.ir.types[type_id].tag == .Multi_Pointer ||
					s.ir.types[type_id].tag == .Bool

			case .Enum:
				cannot_cast =
					s.ir.types[type_id].tag != .Unsigned_Int &&
					s.ir.types[type_id].tag != .Signed_Int

			case .Struct, .Function, .Slice, .Array, .Type, .Void:
				cannot_cast = true

			// Should never happen
			case .Untyped_Int, .Untyped_Float:
				sema_error(
					position,
					"something is wrong with the type system, this should not be reached at all",
				)

				return IR_INVALID
			}

			switch s.ir.types[type_id].tag {
			case .Unsigned_Int:
				cannot_cast = s.ir.types[type_id].tag == .Bool

			case .Single_Pointer, .Multi_Pointer:
				cannot_cast =
					s.ir.types[type_id].tag != .Single_Pointer &&
					s.ir.types[type_id].tag != .Multi_Pointer &&
					s.ir.types[type_id].tag != .Unsigned_Int

			case .Bool:
				cannot_cast =
					s.ir.types[type_id].tag == .Single_Pointer ||
					s.ir.types[type_id].tag == .Multi_Pointer

			case .Signed_Int, .Float:
				cannot_cast =
					s.ir.types[type_id].tag == .Single_Pointer ||
					s.ir.types[type_id].tag == .Multi_Pointer ||
					s.ir.types[type_id].tag == .Bool

			case .Enum:
				cannot_cast =
					s.ir.types[type_id].tag != .Unsigned_Int &&
					s.ir.types[type_id].tag != .Signed_Int

			case .Struct, .Function, .Slice, .Array, .Type, .Void:
				cannot_cast = true

			// Should never happen
			case .Untyped_Int, .Untyped_Float:
				sema_error(
					position,
					"something is wrong with the type system, this should not be reached at all",
				)

				return IR_INVALID
			}

			if cannot_cast {
				sema_error(
					position,
					"cannot cast %v to %v",
					s.ir.types[target_type_id].tag,
					s.ir.types[type_id].tag,
				)
				return IR_INVALID
			}

			return append_value(s, type_id, .Cast, target, type_id)
		} else {
			return target
		}
	}

	if callee_value.tag == .Generic_Function {
		function_node := s.ast.nodes[callee_value.a]
		function_type_node := s.ast.nodes[function_node.a]

		function_parameters_node := s.ast.nodes[function_type_node.a]
		function_parameters_base := function_parameters_node.a
		function_parameters_count := function_parameters_node.b

		function_return_type_node := s.ast.nodes[function_type_node.b]

		generic_parameters_node := s.ast.nodes[callee_value.b]

		generic_parameters_base := generic_parameters_node.a
		generic_parameters_count := u32(generic_parameters_node.b)

		generic_parameters := s.ast.extra[generic_parameters_base:][:generic_parameters_count]

		generic_parameters_map := make(map[string]Ir_Index)

		for generic_parameter_node_id in generic_parameters {
			generic_parameter_node := s.ast.nodes[generic_parameter_node_id]

			generic_parameter := string(
				s.ast.strings[generic_parameter_node.a:][:generic_parameter_node.b],
			)

			generic_parameters_map[generic_parameter] = IR_INVALID
		}

		if call_arguments_count != u32(function_parameters_count) {
			sema_error(
				position,
				"expected '%v' argument(s), got '%v'",
				function_parameters_count,
				call_arguments_count,
			)

			return IR_INVALID
		}

		for i in 0 ..< call_arguments_count {
			call_argument_id := s.ast.extra[call_arguments_base + Ast_Index(i)]

			call_argument := analyze_expr(s, IR_INVALID, call_argument_id)

			if call_argument == IR_INVALID do return IR_INVALID

			append(&call_arguments, call_argument)
		}

		for i in 0 ..< function_parameters_count {
			parameter_type_node := s.ast.nodes[s.ast.extra[function_parameters_base + i * 2 + 1]]

			if !perform_implicit_polymorphism(
				s,
				&generic_parameters_map,
				parameter_type_node,
				s.ir.values[call_arguments[i]].type,
				position,
			) {
				return IR_INVALID
			}
		}

		resize(&call_arguments, 0)

		if result_type_id != IR_INVALID {
			if !perform_implicit_polymorphism(
				s,
				&generic_parameters_map,
				function_return_type_node,
				result_type_id,
				position,
			) {
				return IR_INVALID
			}
		}

		for key, value in generic_parameters_map {
			if value == IR_INVALID {
				sema_error(position, "generic parameter '%s' could not be inferred", key)

				return IR_INVALID
			}
		}

		callee_value_id = analyze_function(
			s,
			IR_INVALID,
			function_node,
			position,
			nil,
			nil,
			generic_parameters_map,
		)
		if callee_value_id == IR_INVALID do return IR_INVALID

		callee_value = s.ir.values[callee_value_id]
		callee_type_id = callee_value.type
		callee_type = s.ir.types[callee_type_id]
	}

	if callee_value.tag == .Load && callee_type.tag == .Function {
		callee_value_id = callee_value.a
		callee_value = s.ir.values[callee_value_id]
	}

	if callee_type.tag == .Single_Pointer {
		pointer_callee_type_id := callee_type_id

		callee_type_id = callee_type.a

		callee_type = s.ir.types[callee_type_id]

		if callee_type.tag != .Function {
			sema_error(
				position,
				"can not call a '%s' value",
				type_to_string_temp(s, pointer_callee_type_id),
			)

			return IR_INVALID
		}
	} else if callee_type.tag != .Function {
		sema_error(position, "can not call a '%s' value", type_to_string_temp(s, callee_type_id))

		return IR_INVALID
	}

	callee_parameters_base := callee_type.a + 1
	callee_parameters_count := u32(s.ir.extra[callee_type.a])

	for i in 0 ..< call_arguments_count {
		callee_parameter_type := s.ir.extra[callee_parameters_base + Ir_Index(i)]
		call_argument_node := s.ast.extra[call_arguments_base + Ast_Index(i)]

		call_argument_id := analyze_expr(s, callee_parameter_type, call_argument_node)

		if call_argument_id == IR_INVALID do return IR_INVALID

		call_argument := s.ir.values[call_argument_id]

		if !check_type_compatibility(s, position, call_argument.type, callee_parameter_type) do return IR_INVALID

		append(&call_arguments, call_argument_id)
	}

	if callee_parameters_count != call_arguments_count {
		sema_error(
			position,
			"expected '%v' argument(s), got '%v'",
			callee_parameters_count,
			call_arguments_count,
		)

		return IR_INVALID
	}

	call_arguments_index := len(s.ir.extra)

	append(&s.ir.extra, Ir_Index(call_arguments_count))
	append(&s.ir.extra, ..call_arguments[:])

	return append_value(s, callee_type.b, .Call, callee_value_id, Ir_Index(call_arguments_index))
}

analyze_foreign_function :: proc(
	s: ^Sema,
	result_type_id: Ir_Index,
	node: Ast_Node,
	position: Position,
	name: Maybe(string),
	binding: Maybe(^Sema_Global_Binding),
) -> Ir_Index {
	if name == nil {
		sema_error(position, "foreign functions must be named")

		return IR_INVALID
	}

	function_type_node := s.ast.nodes[node.a]

	function_type_value := analyze_function_type(s, IR_INVALID, function_type_node, position)

	if function_type_value == IR_INVALID do return IR_INVALID

	function_type_id := unchecked_value_as_type(s, function_type_value)

	function_type := s.ir.types[function_type_id]

	function_id := Ir_Index(len(s.ir.foreign_functions))

	name := Token {
		tag      = .Identifier,
		value    = name.(string),
		position = position,
	}

	append(&s.ir.foreign_functions, Ir_Foreign_Function{name = name, type = function_type_id})

	return append_value(
		s,
		intern_type(s, .Single_Pointer, function_type_id, 0),
		.Foreign_Function,
		function_id,
		0,
	)
}

analyze_function :: proc(
	s: ^Sema,
	result_type_id: Ir_Index,
	node: Ast_Node,
	position: Position,
	name: Maybe(string),
	binding: Maybe(^Sema_Global_Binding),
	generics: Maybe(map[string]Ir_Index) = nil,
) -> Ir_Index {
	function_type_node := s.ast.nodes[node.a]

	parameters_node := s.ast.nodes[function_type_node.a]

	old_scope := s.scope
	s.scope = make_scope(nil)

	if generics != nil {
		for key, value in generics.(map[string]Ir_Index) {
			s.scope.locals[key] = Sema_Local_Binding {
				value    = append_value(s, intern_type(s, .Type, 0, 0), .Type, value, 0),
				constant = true,
			}
		}
	}

	function_type_value := analyze_function_type(s, IR_INVALID, function_type_node, position)

	if function_type_value == IR_INVALID do return IR_INVALID

	function_type_id := unchecked_value_as_type(s, function_type_value)

	function_type := s.ir.types[function_type_id]

	name := Token {
		tag      = .Identifier,
		value    = name == nil ? fmt.tprintf("way_anonymous_function::%v", rand.uint128()) : name.(string),
		position = position,
	}

	old_function := s.function
	old_block := s.block
	old_loop_repeat := s.loop_repeat
	old_loop_breaks := s.loop_breaks

	defer {
		s.function = old_function
		s.block = old_block
		s.scope = old_scope
		s.loop_breaks = old_loop_breaks
		s.loop_repeat = old_loop_repeat
	}

	function_id := Ir_Index(len(s.ir.functions))

	s.function = function_id
	s.block = IR_INVALID
	s.loop_repeat = IR_INVALID
	s.loop_breaks = make([dynamic]Ir_Instruction_Position)

	append(&s.ir.functions, Ir_Function{type = function_type_id, name = name})

	parameter_nodes_base := parameters_node.a
	parameter_nodes_count := parameters_node.b

	if parameters_node.tag != .Function_Named_Parameters && parameter_nodes_count > 0 {
		sema_error(
			position,
			"regular functions must have named parameters, foreign functions don't",
		)

		return IR_INVALID
	}

	function_value := append_value(
		s,
		intern_type(s, .Single_Pointer, function_type_id, 0),
		.Function,
		function_id,
		0,
	)

	if binding != nil {
		binding.(^Sema_Global_Binding).value = function_value
		binding.(^Sema_Global_Binding).state = .Analyzed
	}

	for i in 0 ..< parameter_nodes_count {
		parameter_name_node_id := s.ast.extra[parameter_nodes_base + i * 2]

		parameter_name_node := s.ast.nodes[parameter_name_node_id]
		parameter_name_position := s.ast.positions[parameter_name_node_id]

		parameter_name := string(s.ast.strings[parameter_name_node.a:][:parameter_name_node.b])

		parameter_type_id := s.ir.extra[function_type.a + 1 + Ir_Index(i)]

		parameter_value := append_value(s, parameter_type_id, .Parameter, Ir_Index(i), 0)

		scope_add(&s.scope, parameter_name, parameter_value, true, position)
	}

	if !analyze_block(s, s.ast.nodes[node.b], position) do return IR_INVALID

	if s.block != IR_INVALID && !ends_with_terminator(s) {
		function_type := s.ir.types[function_type_id]

		function_return_type_id := function_type.b

		function_return_type := s.ir.types[function_return_type_id]

		if function_return_type.tag == .Void {
			if s.block == IR_INVALID {
				new_block(s)
			}

			append_instruction(s, .Return, IR_INVALID, 0, 0)
		} else {
			sema_error(
				position,
				"function did not return a value of type '%s'",
				type_to_string_temp(s, function_return_type_id),
			)

			return IR_INVALID
		}
	}

	function := &s.ir.functions[function_id]

	return function_value
}

ends_with_terminator :: proc(s: ^Sema) -> bool {
	function := s.ir.functions[s.function]

	block := function.blocks[s.block]

	if len(block.instructions) == 0 do return false

	last_instruction := block.instructions[len(block.instructions) - 1]

	switch last_instruction.tag {
	case .Return, .Branch, .Conditional_Branch, .Switch, .Unreachable:
		return true

	case .Value, .Store:
		return false

	case:
		return false
	}
}

new_block :: proc(s: ^Sema) -> Ir_Index {
	function := &s.ir.functions[s.function]

	new_block_id := Ir_Index(len(function.blocks))

	append(&function.blocks, Ir_Block{})

	if s.block != IR_INVALID {
		if !ends_with_terminator(s) {
			append_instruction(s, .Branch, new_block_id, 0, 0)
		}
	}

	s.block = new_block_id

	return new_block_id
}

analyze_block :: proc(s: ^Sema, node: Ast_Node, position: Position) -> bool {
	block_id := new_block(s)

	old_scope := s.scope

	s.scope = make_scope(&old_scope)

	defer s.scope = old_scope

	stmts := s.ast.extra[node.a:][:node.b]

	for stmt in stmts {
		analyze_stmt(s, stmt) or_return
	}

	delete(s.scope.locals)

	return true
}

analyze_stmt :: proc(s: ^Sema, node_id: Ast_Index) -> bool {
	node := s.ast.nodes[node_id]
	position := s.ast.positions[node_id]

	#partial switch node.tag {
	case .Block:
		return analyze_block(s, node, position)

	case .Return:
		return analyze_return(s, node, position)

	case .Variable:
		return analyze_local_binding(s, node, position, constant = false)

	case .Constant:
		return analyze_local_binding(s, node, position, constant = true)

	case .Assign:
		return analyze_assign(s, node, position)

	case .If:
		return analyze_if_condition(s, node, position)

	case .While:
		return analyze_while_loop(s, node, position)

	case .Break:
		return analyze_break_stmt(s, position)

	case .Continue:
		return analyze_continue_stmt(s, position)

	case .For:
		return analyze_for_loop(s, node, position)

	case .For_In:
		return analyze_for_in_loop(s, node, position)

	case .Switch:
		return analyze_switch(s, node, position)

	case:
		value := analyze_expr(s, IR_INVALID, node_id)

		if value == IR_INVALID do return false

		append_instruction(s, .Value, value, 0, 0)

		return true
	}
}

analyze_local_binding :: proc(
	s: ^Sema,
	node: Ast_Node,
	position: Position,
	constant: bool,
) -> bool {
	identifier := s.ast.nodes[s.ast.extra[node.a]]

	name := string(s.ast.strings[identifier.a:][:identifier.b])

	explicit_type := IR_INVALID

	explicit_type_node_id := s.ast.extra[node.a + 1]

	if explicit_type_node_id != AST_INVALID {
		type_meta := intern_type(s, .Type, 0, 0)
		type_value_id := analyze_expr(s, type_meta, explicit_type_node_id)

		if type_value_id == IR_INVALID do return false

		type_value := s.ir.values[type_value_id]

		if type_value.type != type_meta {
			sema_error(
				position,
				"expected a type, got '%s'",
				type_to_string_temp(s, type_value.type),
			)
		}

		explicit_type = unchecked_value_as_type(s, type_value_id)
	}

	initializer_node_id := node.b

	initializer := IR_INVALID

	if initializer_node_id != AST_INVALID {
		name_for_initializer := fmt.tprintf("%s::%s", s.ir.functions[s.function].name.value, name)

		initializer = analyze_expr(s, explicit_type, initializer_node_id, name_for_initializer)

		if initializer == IR_INVALID do return false

		if explicit_type != IR_INVALID && !check_type_compatibility(s, position, s.ir.values[initializer].type, explicit_type) do return false
	} else {
		assert(explicit_type != IR_INVALID)

		initializer = append_value(s, explicit_type, .Zero, 0, 0)
	}

	assert(initializer != IR_INVALID)

	if constant {
		if !is_const_value(s, initializer) {
			sema_error(position, "expected a compile-time known constant value")

			return false
		}

		scope_add(&s.scope, name, initializer, constant, position)
	} else {
		initializer_value := s.ir.values[initializer]

		if s.ir.types[initializer_value.type].tag == .Untyped_Int {
			initializer_value.type = intern_type(s, .Signed_Int, 64, 0)

			initializer = append_value_with_struct(s, initializer_value)
		} else if s.ir.types[initializer_value.type].tag == .Untyped_Float {
			initializer_value.type = intern_type(s, .Float, 64, 0)

			initializer = append_value_with_struct(s, initializer_value)
		}

		pointer_type := intern_type(s, .Single_Pointer, initializer_value.type, 0)
		alloca := append_value(s, pointer_type, .Alloca, initializer_value.type, 0)

		append_instruction(s, .Value, alloca, 0, 0)
		append_instruction(s, .Store, alloca, initializer, 0)

		scope_add(&s.scope, name, alloca, constant, position)
	}

	return true
}

analyze_return :: proc(s: ^Sema, node: Ast_Node, position: Position) -> bool {
	assert(s.function != IR_INVALID)

	function := s.ir.functions[s.function]

	function_type_id := function.type

	function_type := s.ir.types[function_type_id]

	assert(function_type.tag == .Function)

	return_type_id := function_type.b

	return_type := s.ir.types[return_type_id]

	if return_type.tag == .Void {
		if node.b != AST_INVALID {
			sema_error(
				position,
				"function of type '%s' should not return a value (return type is 'void')",
				type_to_string_temp(s, function.type),
			)

			return false
		}

		append_instruction(s, .Return, IR_INVALID, 0, 0)
	} else {
		if node.b == AST_INVALID {
			sema_error(
				position,
				"function of type '%s' should return a value (return type is not 'void', it is '%s')",
				type_to_string_temp(s, function.type),
				type_to_string_temp(s, return_type_id),
			)

			return false
		}

		return_value := analyze_expr(s, return_type_id, node.b)

		if return_value == IR_INVALID do return false

		if s.ir.values[return_value].type != return_type_id {
			sema_error(
				position,
				"function of type '%s' should return a value of type '%s', got a value of type '%s'",
				type_to_string_temp(s, function.type),
				type_to_string_temp(s, return_type_id),
				type_to_string_temp(s, s.ir.values[return_value].type),
			)

			return false
		}

		append_instruction(s, .Return, return_value, 0, 0)
	}

	return true
}

analyze_assign :: proc(s: ^Sema, node: Ast_Node, position: Position) -> bool {
	target_value_id := analyze_expr(s, IR_INVALID, node.a)

	if target_value_id == IR_INVALID do return false

	target_value := s.ir.values[target_value_id]

	stored_value_id := analyze_expr(s, target_value.type, node.b)

	if stored_value_id == IR_INVALID do return false

	if target_value.tag == .Load {
		if !check_type_compatibility(s, position, s.ir.values[stored_value_id].type, target_value.type) do return false

		append_instruction(s, .Store, target_value.a, stored_value_id, 0)

		return true
	} else {
		sema_error(position, "cannot assign to an rvalue")

		return false
	}
}

get_last_instruction :: proc(s: ^Sema) -> Ir_Instruction {
	instructions := s.ir.functions[s.function].blocks[s.block].instructions

	if len(instructions) == 0 {
		return Ir_Instruction{a = 0, b = 0, tag = .Unreachable}
	}

	return instructions[len(instructions) - 1]
}

pop_last_instruction :: proc(s: ^Sema) -> Ir_Instruction {
	return pop(&s.ir.functions[s.function].blocks[s.block].instructions)
}

pop_last_branch :: proc(s: ^Sema) {
	if get_last_instruction(s).tag == .Branch {
		pop_last_instruction(s)
	}
}

analyze_if_condition :: proc(s: ^Sema, node: Ast_Node, position: Position) -> bool {
	bool_type := intern_type(s, .Bool, 0, 0)

	condition := analyze_expr(s, bool_type, node.a)

	if condition == IR_INVALID do return false

	if s.ir.values[condition].type != bool_type {
		sema_error(
			position,
			"expected a boolean, got '%s'",
			type_to_string_temp(s, s.ir.values[condition].type),
		)
		return false
	}

	true_case := s.ast.extra[node.b]
	false_case := s.ast.extra[node.b + 1]

	previous_block_id := s.block

	assert(s.ast.nodes[true_case].tag == .Block)

	analyze_block(s, s.ast.nodes[true_case], position) or_return

	true_case_block_id := s.block
	false_case_block_id := IR_INVALID

	if false_case == AST_INVALID {
		false_case_block_id = new_block(s)
	} else if s.ast.nodes[false_case].tag == .Block {
		analyze_block(s, s.ast.nodes[false_case], position) or_return

		false_case_block_id = s.block
	} else {
		assert(s.ast.nodes[false_case].tag == .If)

		false_case_block_id = new_block(s)

		analyze_if_condition(s, s.ast.nodes[false_case], position) or_return
	}

	continuation_block_id := new_block(s)

	s.block = true_case_block_id

	pop_last_branch(s)

	true_case_terminates := ends_with_terminator(s)
	if !true_case_terminates {
		append_instruction(s, .Branch, continuation_block_id, 0, 0)
	}

	s.block = false_case_block_id

	pop_last_branch(s)

	false_case_terminates := ends_with_terminator(s)
	if !false_case_terminates {
		append_instruction(s, .Branch, continuation_block_id, 0, 0)
	}

	s.block = previous_block_id

	pop_last_branch(s)

	if get_last_instruction(s).tag != .Conditional_Branch {
		append_instruction(
			s,
			.Conditional_Branch,
			condition,
			true_case_block_id,
			false_case_block_id,
		)
	}

	if true_case_terminates && false_case_terminates {
		delete(s.ir.functions[s.function].blocks[continuation_block_id].instructions)
		resize(&s.ir.functions[s.function].blocks, len(s.ir.functions[s.function].blocks) - 1)
		s.block = IR_INVALID
	} else {
		s.block = continuation_block_id
	}

	return true
}

analyze_while_loop :: proc(s: ^Sema, node: Ast_Node, position: Position) -> bool {
	old_loop_breaks := s.loop_breaks
	old_loop_repeat := s.loop_repeat

	s.loop_breaks = make([dynamic]Ir_Instruction_Position)

	defer {
		delete(s.loop_breaks)

		s.loop_breaks = old_loop_breaks
		s.loop_repeat = old_loop_repeat
	}

	header_block_id := new_block(s)

	s.loop_repeat = header_block_id

	repeated_block_id := s.block + 1

	s.block = IR_INVALID

	assert(s.ast.nodes[node.b].tag == .Block)

	analyze_block(s, s.ast.nodes[node.b], position) or_return

	append_instruction(s, .Branch, s.loop_repeat, 0, 0)

	s.block = IR_INVALID

	continuation_block_id := new_block(s)

	s.block = header_block_id

	bool_type := intern_type(s, .Bool, 0, 0)

	condition := analyze_expr(s, bool_type, node.a)

	if condition == IR_INVALID do return false

	if s.ir.values[condition].type != bool_type {
		sema_error(
			position,
			"expected a boolean, got '%s'",
			type_to_string_temp(s, s.ir.values[condition].type),
		)
		return false
	}

	pair_index := len(s.ir.extra)

	append_instruction(s, .Conditional_Branch, condition, repeated_block_id, continuation_block_id)

	s.block = repeated_block_id

	s.block = continuation_block_id

	for loop_break in s.loop_breaks {
		s.ir.functions[s.function].blocks[loop_break.block].instructions[loop_break.instruction] =
			{
				tag = .Branch,
				a   = continuation_block_id,
				b   = 0,
			}

	}

	return true
}

analyze_for_loop :: proc(s: ^Sema, node: Ast_Node, position: Position) -> bool {
	old_loop_breaks := s.loop_breaks
	old_loop_repeat := s.loop_repeat
	old_scope := s.scope

	s.scope = make_scope(&old_scope)

	s.loop_breaks = make([dynamic]Ir_Instruction_Position)

	defer {
		delete(s.loop_breaks)
		delete(s.scope.locals)

		s.loop_breaks = old_loop_breaks
		s.loop_repeat = old_loop_repeat
		s.scope = old_scope
	}

	start_stmt := s.ast.extra[node.a]
	condition_expr := s.ast.extra[node.a + 1]
	repeat_stmt := s.ast.extra[node.a + 2]

	if start_stmt != AST_INVALID {
		analyze_stmt(s, start_stmt) or_return
	}

	header_block_id := new_block(s)

	if repeat_stmt != AST_INVALID {
		s.block = IR_INVALID

		s.loop_repeat = new_block(s)

		analyze_stmt(s, repeat_stmt) or_return

		append_instruction(s, .Branch, header_block_id, 0, 0)
	} else {
		s.loop_repeat = header_block_id
	}

	repeated_block_id := s.block + 1

	s.block = IR_INVALID

	assert(s.ast.nodes[node.b].tag == .Block)

	analyze_block(s, s.ast.nodes[node.b], position) or_return

	append_instruction(s, .Branch, s.loop_repeat, 0, 0)

	s.block = IR_INVALID

	continuation_block_id := new_block(s)

	s.block = header_block_id

	bool_type := intern_type(s, .Bool, 0, 0)

	condition :=
		condition_expr == AST_INVALID ? append_value(s, bool_type, .Bool, 1, 0) : analyze_expr(s, bool_type, condition_expr)

	if condition == IR_INVALID do return false

	if s.ir.values[condition].type != bool_type {
		sema_error(
			position,
			"expected a boolean, got '%s'",
			type_to_string_temp(s, s.ir.values[condition].type),
		)
		return false
	}

	pair_index := len(s.ir.extra)

	append_instruction(s, .Conditional_Branch, condition, repeated_block_id, continuation_block_id)

	s.block = continuation_block_id

	for loop_break in s.loop_breaks {
		s.ir.functions[s.function].blocks[loop_break.block].instructions[loop_break.instruction] =
			{
				tag = .Branch,
				a   = continuation_block_id,
				b   = 0,
			}

	}

	return true
}

analyze_for_in_loop :: proc(s: ^Sema, node: Ast_Node, position: Position) -> bool {
	old_loop_breaks := s.loop_breaks
	old_loop_repeat := s.loop_repeat
	old_scope := s.scope

	s.scope = make_scope(&old_scope)

	s.loop_breaks = make([dynamic]Ir_Instruction_Position)

	defer {
		delete(s.loop_breaks)
		delete(s.scope.locals)

		s.loop_breaks = old_loop_breaks
		s.loop_repeat = old_loop_repeat
		s.scope = old_scope
	}

	name_node_id := s.ast.extra[node.a]
	slice_node_id := s.ast.extra[node.a + 1]

	name_node := s.ast.nodes[name_node_id]
	name := string(s.ast.strings[name_node.a:][:name_node.b])

	assert(s.ast.nodes[node.b].tag == .Block)

	slice := analyze_expr(s, IR_INVALID, slice_node_id)

	if slice == IR_INVALID do return false

	slice_type_id := s.ir.values[slice].type
	slice_type := s.ir.types[slice_type_id]

	if slice_type.tag != .Slice {
		sema_error(
			s.ast.positions[slice_node_id],
			"can only iterate over a slice, got '%s'",
			type_to_string_temp(s, slice_type_id),
		)

		return false
	}

	element_type_id := slice_type.a
	index_type_id := intern_type(s, .Signed_Int, 64, 0) // same type as `.len`
	bool_type_id := intern_type(s, .Bool, 0, 0)

	slice_ptr_type_id := intern_type(s, .Single_Pointer, slice_type_id, 0)
	index_ptr_type_id := intern_type(s, .Single_Pointer, index_type_id, 0)
	element_ptr_type_id := intern_type(s, .Single_Pointer, element_type_id, 0)
	multi_ptr_type_id := intern_type(s, .Multi_Pointer, element_type_id, 0)

	slice_local := append_value(s, slice_ptr_type_id, .Alloca, slice_type_id, 0)
	index_local := append_value(s, index_ptr_type_id, .Alloca, index_type_id, 0)
	element_local := append_value(s, element_ptr_type_id, .Alloca, element_type_id, 0)

	append_instruction(s, .Value, slice_local, 0, 0)
	append_instruction(s, .Value, index_local, 0, 0)
	append_instruction(s, .Value, element_local, 0, 0)

	append_instruction(s, .Store, slice_local, slice, 0)
	append_instruction(s, .Store, index_local, append_int_value(s, index_type_id, 0), 0)

	scope_add(&s.scope, name, element_local, false, s.ast.positions[name_node_id])

	header_block_id := new_block(s)

	// repeat block: index += 1, back to header (also the `continue` target)
	s.block = IR_INVALID
	s.loop_repeat = new_block(s)

	{
		i := append_value(s, index_type_id, .Load, index_local, 0)
		one := append_int_value(s, index_type_id, 1)
		next := append_value(s, index_type_id, .Add, i, one)

		append_instruction(s, .Store, index_local, next, 0)
		append_instruction(s, .Branch, header_block_id, 0, 0)
	}

	// body entry: element = slice[index]
	s.block = IR_INVALID
	body_block_id := new_block(s)

	{
		slice_value := append_value(s, slice_type_id, .Load, slice_local, 0)
		base := append_value(s, multi_ptr_type_id, .Get_Slice_Ptr, slice_value, 0)
		i := append_value(s, index_type_id, .Load, index_local, 0)
		element_ptr := append_value(s, element_ptr_type_id, .Get_Element_Ptr, base, i)
		element := append_value(s, element_type_id, .Load, element_ptr, 0)

		append_instruction(s, .Store, element_local, element, 0)
	}

	// analyze_block branches from body_block_id into its own first block
	analyze_block(s, s.ast.nodes[node.b], position) or_return

	append_instruction(s, .Branch, s.loop_repeat, 0, 0)

	s.block = IR_INVALID

	continuation_block_id := new_block(s)

	// header: index < slice.len
	s.block = header_block_id

	{
		i := append_value(s, index_type_id, .Load, index_local, 0)
		slice_value := append_value(s, slice_type_id, .Load, slice_local, 0)
		length := append_value(s, index_type_id, .Get_Slice_Len, slice_value, 0)
		condition := append_value(s, bool_type_id, .Lt, i, length)

		pair_index := len(s.ir.extra)

		append_instruction(s, .Conditional_Branch, condition, body_block_id, continuation_block_id)
	}

	s.block = continuation_block_id

	for loop_break in s.loop_breaks {
		if loop_break.instruction == IR_INVALID do continue

		s.ir.functions[s.function].blocks[loop_break.block].instructions[loop_break.instruction] =
			{
				tag = .Branch,
				a   = continuation_block_id,
				b   = 0,
			}
	}

	return true
}

analyze_break_stmt :: proc(s: ^Sema, position: Position) -> bool {
	if s.loop_repeat == IR_INVALID {
		sema_error(position, "break statemenet must be inside a loop")

		return false
	}

	append(
		&s.loop_breaks,
		Ir_Instruction_Position {
			block = s.block,
			instruction = append_instruction(s, .Branch, 0, 0, 0),
		},
	)

	return true
}

analyze_continue_stmt :: proc(s: ^Sema, position: Position) -> bool {
	if s.loop_repeat == IR_INVALID {
		sema_error(position, "continue statemenet must be inside a loop")

		return false
	}

	append_instruction(s, .Branch, s.loop_repeat, 0, 0)

	return true
}

analyze_switch :: proc(s: ^Sema, node: Ast_Node, position: Position) -> bool {
	target := analyze_expr(s, IR_INVALID, node.a)

	if target == IR_INVALID do return false

	target_type_id := s.ir.values[target].type
	target_type := s.ir.types[target_type_id]

	if !is_int_type(target_type) && !is_float_type(target_type) && target_type.tag != .Enum {
		sema_error(
			position,
			"expected an integer, float, or enum, got '%s'",
			type_to_string_temp(s, target_type_id),
		)

		return false
	}

	header_block_id := s.block

	cases_base := s.ast.extra[node.b + 1]
	cases_count := s.ast.extra[node.b + 2]

	cases := make([]Ir_Index, cases_count * 2)

	defer delete(cases)

	case_blocks_end := make([]Ir_Index, cases_count)

	defer delete(case_blocks_end)

	for i : Ast_Index = 0; i < cases_count; i += 1 {
		case_value_node := s.ast.extra[cases_base + i * 2]
		case_block_node := s.ast.extra[cases_base + i * 2 + 1]

		case_value := analyze_expr(s, target_type_id, case_value_node)

		if case_value == IR_INVALID do return false

		case_value_type_id := s.ir.values[case_value].type

		if !check_type_compatibility(s, s.ast.positions[case_value_node], case_value_type_id, target_type_id) do return false

		cases[i * 2] = case_value
		cases[i * 2 + 1] = s.block + 1

		analyze_block(s, s.ast.nodes[case_block_node], s.ast.positions[case_block_node]) or_return

		case_blocks_end[i] = s.block
	}

	default_block_node := s.ast.extra[node.b]

	default_block_start := s.block + 1

	if default_block_node != AST_INVALID {
		analyze_block(s, s.ast.nodes[default_block_node], s.ast.positions[default_block_node]) or_return
	}

	function := &s.ir.functions[s.function]

	continuation_block_id := Ir_Index(len(function.blocks))

	append(&function.blocks, Ir_Block{})

	if default_block_node != AST_INVALID {
		pop_last_branch(s)

		append_instruction(s, .Branch, continuation_block_id, 0, 0)
	}

	for case_block_end in case_blocks_end {
		s.block = case_block_end

		pop_last_branch(s)

		append_instruction(s, .Branch, continuation_block_id, 0, 0)
	}


	base := Ir_Index(len(s.ir.extra))

	append(&s.ir.extra, ..cases)

	b := Ir_Index(len(s.ir.extra))

	append(&s.ir.extra, base, Ir_Index(cases_count))

	s.block = header_block_id

	pop_last_branch(s)

	append_instruction(s, .Switch, target, default_block_node != AST_INVALID ? default_block_start : continuation_block_id, b)

	s.block = continuation_block_id

	return true
}
