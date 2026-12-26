package p

type Set[T comparable] map[T]struct{}

func (s Set[T]) Add(v T) { s[v] = struct{}{} }

var text = `
<<<<<<< HEAD
a
=======
b
>>>>>>> other
`
