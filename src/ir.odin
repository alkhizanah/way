package main

Ir_Index :: distinct u32

IR_INVALID :: max(Ir_Index)

Ir_Type_Tag :: enum {
	// a is an index into extra which has parameter types,
	// first element is the amount and the rest are the type indices,
	// b is an index to a return type
	Function,

	// a is the child type
	Single_Pointer,
	Multi_Pointer,
	Slice,

	// a is the child type, b is the amount of elements
	Array,

	// a is an index into ir.names for the name of the struct (which might be IR_INVALID for unnamed structs)
	// b is an index into the pair (fields base, fields count)
	// 	 each field has a name index (into ir.names) and a type index (into ir.types)
	Struct,

	// a is an index into ir.names for the name of the enum (which might be IR_INVALID for unnamed enums)
	// b is an index into three entries (backing integer type, fields base, fields count)
	// 	 each field has a name index (into ir.names) and a value index (into ir.values)
	Enum,

	// a is the bit width in these
	Unsigned_Int,
	Signed_Int,
	Float,

	// no payload is needed
	Untyped_Int,
	Untyped_Float,
	Type,
	Void,
	Bool,
}

Ir_Type :: struct {
	a:   Ir_Index,
	b:   Ir_Index,
	tag: Ir_Type_Tag,
}

Ir_Value_Tag :: enum {
	// a is upper bits and b is the lower bits for these
	Int,
	Float,

	// a is an index into strings and b is the amount of bytes the string contains
	String,

	// a is either 1 or 0
	Bool,

	// a is an index for a global variable
	Global,

	// a is an index to a function
	Function,

	// a is an index into the ast node of the function and b is an index into the ast node of the generic parameters
	Generic_Function,

	// a is an index to a foreign function
	Foreign_Function,

	// a is an index to the target and b is a pair of start and end (must not be IR_INVALID)
	Slice,

	// a is the base, and b is count, and the array contains the values sorted as the order of declaration in the struct type
	Struct,

	// a is an index to a type
	Type,

	// a is the index to the target
	Cast,

	// two value indices as operands
	Add,
	Sub,
	Mul,
	Div,
	Mod,
	Bit_Or,
	Bit_Xor,
	Bit_And,
	Bit_Shl,
	Bit_Shr,

	// two value indices as operands, all of them produce Bool value
	Eql,
	Neq,
	Lt,
	Gt,
	Lte,
	Gte,

	// requires only one index to a value operand in a
	Negate,
	Bool_Not,
	Bit_Not,

	// a is an index to a type
	Alloca,

	// a is an index to value which is the pointer
	Load,

	// a is an index to value which is the base pointer, and b is an index to the value which is the offset
	Get_Element_Ptr,

	// a is an index to value which is the array, and b is an index to the offset (use Get_Element_Ptr if you have a pointer to the array instead)
	Get_Array_Element,

	// a is an index to value which is the struct, and b is the offset (use Get_Element_Ptr if you have a pointer to the struct instead)
	Get_Struct_Field,

	// a is an index to the slice value
	Get_Slice_Ptr,
	Get_Slice_Len,

	// a is an index to a value which is the callee, b is an index into extra for call arguments
	Call,

	// a is an index for which parameter this is
	Parameter,

	// no payload is needed
	Zero, // zero initializer of the type it is associated with
	Null, // a null pointer that should not be dereferenced
}

Ir_Value :: struct {
	a:    Ir_Index,
	b:    Ir_Index,
	type: Ir_Index,
	tag:  Ir_Value_Tag,
}

Ir_Instruction_Tag :: enum {
	// a is a value index (this is needed for values that do side effect but its return is not needed)
	Value,

	// a is an index to value which is the pointer, and b is an index to the value to store
	Store,

	// a is an index to the target, b is an index to the default block, and c is an index to the switch cases
	Switch,

	// a is a block index to branch into
	Branch,

	// a is a value index which is the condition and b is an index to true case block index, and c is false case block index
	Conditional_Branch,

	// a is a value index which may be IR_INVALID then the function returns with no value
	Return,

	// doesn't need a payload, and should never be reached
	Unreachable,
}

Ir_Instruction :: struct {
	a:   Ir_Index,
	b:   Ir_Index,
	c:   Ir_Index,
	tag: Ir_Instruction_Tag,
}

Ir_Block :: struct {
	instructions: [dynamic]Ir_Instruction,
}

Ir_Function :: struct {
	name:   Token,
	type:   Ir_Index,
	blocks: [dynamic]Ir_Block,
}

Ir_Foreign_Function :: struct {
	name: Token,
	type: Ir_Index,
}

Ir_Global :: struct {
	name:  Token,
	value: Ir_Index,
}

Ir :: struct {
	values:            [dynamic]Ir_Value,
	types:             [dynamic]Ir_Type,
	extra:             [dynamic]Ir_Index,
	positions:         [dynamic]Position,
	functions:         [dynamic]Ir_Function,
	foreign_functions: [dynamic]Ir_Foreign_Function,
	globals:           [dynamic]Ir_Global,
	strings:           [dynamic]byte,
	names:           [dynamic]string,
}

is_untyped_type :: proc(type: Ir_Type) -> bool {
	#partial switch type.tag {
	case .Untyped_Int, .Untyped_Float:
		return true

	case:
		return false
	}
}

is_float_type :: proc(type: Ir_Type) -> bool {
	#partial switch type.tag {
	case .Untyped_Float, .Float:
		return true

	case:
		return false
	}
}

is_int_type :: proc(type: Ir_Type) -> bool {
	#partial switch type.tag {
	case .Unsigned_Int, .Signed_Int, .Untyped_Int:
		return true

	case:
		return false
	}
}
