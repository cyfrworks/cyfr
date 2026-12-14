// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package ops

import (
	"bytes"
	"encoding/json"
	"fmt"
	"math/big"
	"reflect"
)

// Field separates an omitted argument from its explicit zero value. Generated
// structs use omitzero so an unset field is absent from the wire object.
type Field[T any] struct {
	value   T
	present bool
}

// Value supplies an argument, including false, zero and empty values.
func Value[T any](value T) Field[T] { return Field[T]{value: value, present: true} }

// Nullable supplies a non-null value for a nullable argument.
func Nullable[T any](value T) Field[*T] { return Value(&value) }

// Get answers the value and whether it was present.
func (field Field[T]) Get() (T, bool) { return field.value, field.present }

// IsZero is used by encoding/json's omitzero field option.
func (field Field[T]) IsZero() bool { return !field.present }

// MarshalJSON encodes the supplied value. Omission is handled by its parent.
func (field Field[T]) MarshalJSON() ([]byte, error) { return json.Marshal(field.value) }

// UnmarshalJSON preserves explicit presence when reading typed JSON arguments.
// A custom unmarshaler does not inherit its caller's UseNumber, so it decodes
// with its own.
func (field *Field[T]) UnmarshalJSON(data []byte) error {
	var value T
	if err := checkNulls(data, reflect.TypeFor[T]()); err != nil {
		return err
	}
	decoder := json.NewDecoder(bytes.NewReader(data))
	decoder.UseNumber()
	if err := decoder.Decode(&value); err != nil {
		return err
	}
	*field = Value(value)
	return nil
}

// decodeRecord checks JSON presence before Go decoding can turn a missing or
// null scalar into its zero value. Field tags come from generated declarations.
// A JSON value keeps every number as written (json.Number), so the gate
// receives 9007199254740993 and 1.0, not their float64 roundings.
func decodeRecord(data []byte, target any) error { return decodeFields(data, target, true) }

// decodeAnswer reads an answer's record as decodeRecord reads arguments, but
// ignores a field the declaration does not name, so a newer CYFR's addition
// still reads.
func decodeAnswer(data []byte, target any) error { return decodeFields(data, target, false) }

// ReadAnswer reads a tool's result, as the client handed it (its numbers
// kept as written), into target, a generated answer type: a missing or null
// required field, at any depth, and an enum value the type does not list are
// errors; a field the type does not name is ignored.
func ReadAnswer(result map[string]any, target any) error {
	data, err := json.Marshal(result)
	if err != nil {
		return err
	}
	decoder := json.NewDecoder(bytes.NewReader(data))
	decoder.UseNumber()
	return decoder.Decode(target)
}

// Int is an answer's integer, read as Prima's cast reads one: a JSON number
// with no fraction, so 25 and 25.0 are both 25. A quoted number is a string,
// not an integer.
type Int int

// UnmarshalJSON reads a JSON number that is exactly an integer an int holds.
// The token is read as the exact rational it writes, so a fraction past a
// float's precision (9223372036854775807.25) is still a fraction, and a
// string token ("25", quotes and all) is no number at all.
func (value *Int) UnmarshalJSON(data []byte) error {
	exact, ok := new(big.Rat).SetString(string(data))
	if !ok || !exact.IsInt() {
		return fmt.Errorf("%s is not an integer", data)
	}
	whole := exact.Num()
	if !whole.IsInt64() || int64(int(whole.Int64())) != whole.Int64() {
		return fmt.Errorf("%s is out of range", data)
	}
	*value = Int(whole.Int64())
	return nil
}

// decodeEnum reads a string that must be one of values.
func decodeEnum(data []byte, target *string, values ...string) error {
	var value string
	if err := json.Unmarshal(data, &value); err != nil {
		return err
	}
	for _, allowed := range values {
		if value == allowed {
			*target = value
			return nil
		}
	}
	return fmt.Errorf("%q is not one of %q", value, values)
}

func decodeFields(data []byte, target any, strict bool) error {
	var raw map[string]json.RawMessage
	if err := json.Unmarshal(data, &raw); err != nil {
		return err
	}
	if raw == nil {
		return fmt.Errorf("arguments must be an object")
	}
	typ := reflect.TypeOf(target).Elem()
	allowed := make(map[string]bool, typ.NumField())
	for i := 0; i < typ.NumField(); i++ {
		field := typ.Field(i)
		tag := field.Tag.Get("json")
		if tag == "" || tag == "-" {
			continue
		}
		name, optional := tag, false
		if at := bytes.IndexByte([]byte(tag), ','); at >= 0 {
			name, optional = tag[:at], true
		}
		allowed[name] = true
		value, present := raw[name]
		if !present && !optional {
			return fmt.Errorf("missing required field: %s", name)
		}
		if present && !optional {
			if err := checkNulls(value, field.Type); err != nil {
				return fmt.Errorf("field %s: %w", name, err)
			}
		}
	}
	if !strict {
		// Go's decoder folds case, so a field the type does not name but
		// spells like one it does would be read into it: only the fields
		// named exactly are decoded.
		named := make(map[string]json.RawMessage, len(raw))
		for name, value := range raw {
			if allowed[name] {
				named[name] = value
			}
		}
		filtered, err := json.Marshal(named)
		if err != nil {
			return err
		}
		data = filtered
	}
	decoder := json.NewDecoder(bytes.NewReader(data))
	decoder.UseNumber()
	if strict {
		for name := range raw {
			if !allowed[name] {
				return fmt.Errorf("unknown argument field: %s", name)
			}
		}
		decoder.DisallowUnknownFields()
	}
	return decoder.Decode(target)
}

var rawMessage = reflect.TypeFor[json.RawMessage]()

// Go's decoder accepts null for scalars, including collection elements. Refuse
// it before decoding so invalid input cannot silently become an allowed zero.
// A json.RawMessage is a JSON value kept whole, whatever it holds.
func checkNulls(data []byte, typ reflect.Type) error {
	if typ == rawMessage {
		return nil
	}
	if bytes.Equal(bytes.TrimSpace(data), []byte("null")) {
		if typ.Kind() != reflect.Pointer && typ.Kind() != reflect.Interface {
			return fmt.Errorf("null is not allowed for this argument")
		}
		return nil
	}
	switch typ.Kind() {
	case reflect.Pointer:
		return checkNulls(data, typ.Elem())
	case reflect.Slice:
		var values []json.RawMessage
		if err := json.Unmarshal(data, &values); err != nil {
			return err
		}
		for _, value := range values {
			if err := checkNulls(value, typ.Elem()); err != nil {
				return err
			}
		}
	case reflect.Map:
		var values map[string]json.RawMessage
		if err := json.Unmarshal(data, &values); err != nil {
			return err
		}
		for _, value := range values {
			if err := checkNulls(value, typ.Elem()); err != nil {
				return err
			}
		}
	}
	return nil
}
