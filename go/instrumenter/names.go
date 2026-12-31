package main

import (
	"errors"
	"go/ast"
	"go/token"
	"go/types"
	"strings"
)

// names is what the checker of Go says about the variables of one file.
// The file is checked alone: what comes from an import or from another file
// of the package is unknown to it, and that is no error here. The compiler
// has the last word: a variable wrongly called unused only has no value.
type names struct {
	pkg  *types.Package
	info types.Info
	// Where the variables that the compiler will refuse are declared.
	unused map[token.Pos]bool
	// Variables that may change after their declaration.
	written map[types.Object]bool
	// `i := i`: the variable that the new one has the value of.
	copies map[types.Object]types.Object
}

type noImports struct{}

func (noImports) Import(string) (*types.Package, error) {
	return nil, errors.New("not looked at")
}

func namesOf(fset *token.FileSet, file *ast.File) (found *names) {
	n := &names{
		info: types.Info{
			Defs: map[*ast.Ident]types.Object{},
			Uses: map[*ast.Ident]types.Object{},
		},
		unused:  map[token.Pos]bool{},
		written: map[types.Object]bool{},
		copies:  map[types.Object]types.Object{},
	}
	// The checker sees programs that are half written. If one stops it,
	// the file has its values as if there were no checker.
	defer func() {
		if recover() != nil {
			found = &names{}
		}
	}()
	config := types.Config{
		Importer:    noImports{},
		FakeImportC: true,
		Error: func(err error) {
			var typed types.Error
			// "declared and not used: x", and before 1.20 "x declared but
			// not used".
			if errors.As(err, &typed) && typed.Soft && strings.Contains(typed.Msg, "declared") && strings.Contains(typed.Msg, "not used") {
				n.unused[typed.Pos] = true
			}
		},
	}
	n.pkg, _ = config.Check(file.Name.Name, fset, []*ast.File{file}, &n.info)
	ast.Inspect(file, func(node ast.Node) bool {
		switch typed := node.(type) {
		case *ast.AssignStmt:
			for index, left := range typed.Lhs {
				n.write(left)
				n.copy(typed, index)
			}
		case *ast.IncDecStmt:
			n.write(typed.X)
		case *ast.RangeStmt:
			n.write(typed.Key)
			n.write(typed.Value)
		case *ast.Ident:
			// The checker did not get to this name: `key` in
			// `http.Header{key: …}` may be a field for it, and it leaves
			// some expressions whose type is not known. It may be a use.
			if typed.Obj != nil && n.object(typed) == nil {
				delete(n.unused, typed.Obj.Pos())
			}
		case *ast.UnaryExpr:
			if typed.Op == token.AND {
				n.write(typed.X)
			}
		}
		return true
	})
	return n
}

// write notes a variable that is given another value, whole or in part, or
// whose address is taken.
func (n *names) write(expr ast.Expr) {
	for {
		switch typed := expr.(type) {
		case *ast.ParenExpr:
			expr = typed.X
		case *ast.SelectorExpr:
			expr = typed.X
		case *ast.IndexExpr:
			expr = typed.X
		case *ast.Ident:
			if object := n.info.Uses[typed]; object != nil {
				n.written[object] = true
			}
			return
		default:
			return
		}
	}
}

func (n *names) copy(stmt *ast.AssignStmt, index int) {
	if stmt.Tok != token.DEFINE || len(stmt.Lhs) != len(stmt.Rhs) {
		return
	}
	left, isName := stmt.Lhs[index].(*ast.Ident)
	right, fromName := stmt.Rhs[index].(*ast.Ident)
	if !isName || !fromName || left.Name != right.Name {
		return
	}
	if created, original := n.info.Defs[left], n.info.Uses[right]; created != nil && original != nil {
		n.copies[created] = original
	}
}

// object is the variable that a name declares or stands for.
func (n *names) object(ident *ast.Ident) types.Object {
	if object := n.info.Defs[ident]; object != nil {
		return object
	}
	return n.info.Uses[ident]
}

// isUnused says that the compiler refuses the variable: reading it in the
// copy would hide the error.
func (n *names) isUnused(object types.Object) bool {
	return object != nil && n.unused[object.Pos()]
}

// reads says that a name, written at `at`, is that variable, or a copy of it
// that nobody changes.
func (n *names) reads(name string, at token.Pos, object types.Object) bool {
	if n.pkg == nil || object == nil {
		return true
	}
	inner := n.pkg.Scope().Innermost(at)
	if inner == nil {
		return true
	}
	_, seen := inner.LookupParent(name, at)
	for seen != object {
		original := n.copies[seen]
		if original == nil || n.written[seen] {
			return false
		}
		seen = original
	}
	return true
}
