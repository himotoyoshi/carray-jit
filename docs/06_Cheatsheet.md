# Cheatsheet

Ten entry points: the nine `jit_` methods this gem puts on `CArray`, and
`CArray.fuse`, which is CArray's own and gets the compiler from this gem being
installed. The examples are fragments: the arrays and numbers they name (`a`,
`b`, `out`, `rows`, ...) are defined around them, and `...` stands for code
left out.

## Which one

| What you are doing | Write |
|---|---|
| An expression over whole arrays | `CArray.fuse` |
| The same, in one pass with no intermediates | `CArray.jit_each` |
| The same, and you want the result back | `CArray.jit_map` |
| A cell reads its neighbours, or the one computed before it | `CArray.jit_for` |
| A cell reads a window, and the edge needs a rule | `CArray.jit_stencil` |
| Fill an array from its own indices | `array.jit_init` |
| An index repeats and is summed | `CArray.jit_contract` |
| An index repeats and is *not* summed -- a point number, a batch | `CArray.jit_contract(:p)`, naming the result's axes |
| Call a C function someone else compiled | `CArray.jit_extern` |
| Compile a C function of your own | `CArray.jit_function` |
| Compile a body and call it where it stands, on the locals around it | `CArray.jit_call` |
| Draw random numbers inside a kernel | `CArray::Rng` + `r.random` |
| Bring a scalar in from outside, or accumulate into one | `CScalar` -- `s[]` is the value |

The dividing line among the first four is **what reaches what**. Element-wise
work reaches no neighbour, so it names no index and needs no extent. A cell
that reaches another cell has to say which one, which is what an index is for.

---

## Whole arrays

```ruby
out[] = CArray.fuse { a + b * 2 }
```

Needs no compiler. Without this gem CArray walks the expression; with it, the
expression is compiled instead, without being asked and without changing the
answer. An expression the compiler cannot address goes back to CArray. This is
the only entry point here that is not `jit_`-prefixed, and the only one that
works with no compiler on the machine.

## Cell by cell

```ruby
CArray.jit_each { out = a + b * 2 }        # writes; returns the kernel
larger = CArray.jit_map { a > b ? a : b }  # returns a new array
```

Arrays are the names the block closes over -- nothing is named twice. Every
name is a *cell*: `out = ...` writes the cell of the array `out` names outside.
A name that is not an array out there is an ordinary local.

`jit_each` writes and hands back the kernel; `jit_map` allocates the result,
typed from the block's last value, and hands that back. Neither takes block
parameters.

## Naming the index

```ruby
CArray.jit_for(1...6) { |i| x[i] = x[i-1] * 2 }
```

The parameters are the loop indices and the arguments are their extents, one
each, an Integer `n` standing for `0...n`. Naming an index is what lets a cell
reach `x[i-1]`. The direction an axis runs is the extent's -- a Range runs up,
`(n-2).step(0, -1)` runs down -- and is not checked against what the body reads.

An inner loop counts up with `(a...b).each` or `n.times`, and by a stride with
`a.step(b, s)` -- `(n-1).step(0, -1)` for a sweep back down a row. Its index
addresses writes as well as reads, which is a cell's own workspace:

```ruby
CArray.jit_for(rows) { |i|
  (0...width).each { |k| work[i, k] = ... }          # fill the row
  (width-1).step(0, -1) { |k| ... work[i, k] ... }   # and walk back down it
}
```

`x.nan?` and `x.finite?` are the guards; `infinite?` is refused, answering
nil or ±1 rather than a boolean. `x.clamp(low, high)` bounds a value, with the
value and both bounds one class.

An operator assignment is the assignment it stands for: `total += a[i]`,
`work[i, k] *= 2.0`, `counts[bin[i]] += 1`.

A parallel assignment settles every value before it writes anything, which is
how a recurrence advances: `a, b = b, a + b`, `a[i], a[j] = a[j], a[i]`. One
value per name, written out -- the readings that take a single value apart
(`a, b = f(x)`, `a, *rest =`, `a, (b, c) =`) are each refused by name.

`fastmath:` says whether the kernel may differ in its last bits from the Ruby
loop. Default is `CArray::JIT.fastmath` (`true`). It allows two things: a
reduction's accumulator is split into partial sums, and a math function is
computed by its vector form where the C library has one (glibc on x86_64).
Pass `false` for the answer of the loop -- a compensated summation, or
checking against the loop.

A `CArray` the block makes is a C array of the block's own -- in any block
but a contraction's, of any number of axes, cleared at the line each pass
unless it is `CArray.empty(:type, [n])`. Note `CArray.float32` is float32 and
`CArray.cmplx64` is cmplx64. Up to 4 KiB it stands in the frame; past that,
or where the shape is written over an integer the block captured
(`CArray.float64(n)`), the kernel allocates it at its entry and frees it at
its exit -- and then every subscript is checked where the cell is reached,
and a C function takes it only through a pointer with no length. Where the kernel carries masks
each cell gets a mask byte beside it, so `w[k] = UNDEF` and `w[k] == UNDEF`
are written as a captured array's are -- but `sum`, `min`, `max`, `sort` and
a C function take no such array.

```ruby
CArray.jit_for(rows) { |i|
  counts = CArray.int64(256)                # int64_t counts[256]; + memset
  (0...cols).each { |j| counts[labels[i, j]] += 1 }
  ...
}
```

Four functions come with the compiler, over a local array of one axis. Bare
calls, not methods on the array -- `w.sum` is refused.

| Written | Is | Notes |
|---|---|---|
| `sum(w)` | a value | in index order from cell 0; no partial sums. Boolean refused |
| `min(w)` | a value | a NaN is skipped wherever it stands; all NaN gives `NaN` |
| `max(w)` | a value | the same. Complex and boolean refused |
| `sort(w)` | a **statement** | ascending, in place, NaN last. A network up to 16 cells, an insertion sort above |

```ruby
CArray.jit_for(rows) { |i|                  # the median of each row
  w = CArray.float64(9)
  (0...9).each { |k| w[k] = a[i, k] }
  sort(w)
  out[i] = w[4]
}
```

## Filling from the indices

```ruby
CArray.float64(3, 4).jit_init { |i, j| i * 10.0 + j }
grid = CArray.float64(n)
grid.jit_init { |i| Math.sin(i * step) }                # fills in place
```

`jit_init` fills every cell of the receiver from the indices of that cell, one
block parameter per axis, as a constructor block does -- and hands the receiver
back. What is compiled is the whole fill, so the block reaches the same subset
every other kernel does and closes over arrays the same way. A block that names
no index is `jit_each`'s work, and is refused here saying so.

## A scalar from outside

```ruby
gain  = CScalar.float64() { 2.0 }
total = CScalar.int32()

CArray.jit_each { out = signal * gain }         # read at every cell
CArray.jit_for(a.size) { |i| total[] += a[i] }  # and written like any cell
```

A captured Numeric has no data type of its own, so a local seeded from one has
none either; a `CScalar` is a value with a type, which is what makes it the way
to hand a kernel a scalar and the way to take one back out. `s[]` is the value
and `s[] = ...` puts one back.  A bare `s` reads the value too, there being no
axis to walk; written to, a bare name is a local of the block's own, so an
accumulator is `s[] = s[] + ...` and not `s = s + ...`.

Every iteration writing the one cell it has is what makes it an accumulator,
and what is left is what the same Ruby loop leaves. `CScalar.int32()` is that one
cell zero-filled, as `CArray.int32(1)` is; write `CScalar.int32() { 0 }` where the
starting value is part of what the code says.

See [CScalar](02_KernelShapes.md#a-cscalar-is-a-value-with-a-home) for how the
two routes reach it -- `jit_each` stretches it at a stride of zero, `jit_for`
reads it where it lies.

## Windows

```ruby
smoothed = CArray.jit_stencil(image) { |a|
  0.25 * (a[-1, 0] + a[1, 0] + a[0, -1] + a[0, 1])
}
```

Arrays are **given**, not closed over, and the parameters are windows onto them
in that order: `a[0, 0]` is the cell, `a[-1, 1]` a neighbour. The block's value
is what the cell gets.

| Keyword | Meaning |
|---|---|
| `border: :mask` | a cell whose window falls off is `UNDEF` -- not computed (default) |
| `border: :skip` | that cell is left as it was found |
| `border: :zero` | a read that falls off gives 0, and the cell is computed |
| `border: :clamp` | such a read gives the nearest cell inside |
| `border: :wrap` | such a read comes back the other side |
| `type:` | the data type to collect into; without it, the block's value's |
| `into:` | write into an array of yours, which then decides the type |

`type:` and `into:` together are refused.

An array narrower than the window along some axis is computed whole under
`:zero`, `:clamp` and `:wrap`, and refused under `:mask` and `:skip`, where no
cell would be computed.

## Contraction over a repeated index

```ruby
c = CArray.jit_contract { |i, j, k| a[i,k] * b[k,j] }   # a matrix product
    CArray.jit_contract { |i, j, k| c[i,j] = a[i,k] * b[k,j] }
n = CArray.jit_contract(:p) { |k| x[p,k] * y[p,k] }    # the axes named: one per point
d = CArray.jit_contract(:a) { q[a,a] }                 # the diagonal, not the trace
```

**An index that repeats is summed**, however often it repeats. One that appears
once is free and becomes an axis of the result, in the order the block named
them -- so `{ |j, i, k| ... }` is the transpose. **An index named in the
arguments is free however often it appears**, which is the third clause and
what puts the diagonal and the per-point quantity here rather than in a loop.

Naming one axis names them all: the argument list is the result's axes and
their order, so a parameter left at a single position is refused there as it is
under the convention. No extent is given: each index's extent comes from the
axes it addresses. The sum is split into partial sums, as `jit_for`'s reduction
is -- `fastmath: false` on the call, or `CArray::JIT.fastmath = false`, is
the serial order.

Assigning into an array of yours says where to put it and in what order its
axes lie. It does **not** decide what is summed -- so `total[i] = a[i,k]` is
refused, because nothing in `a[i,k]` stands in for a sigma. That is `sum(axis:)`.

## C functions

```ruby
j0 = CArray.jit_extern("double j0(double)", from: "libgsl")
sq = CArray.jit_function("double (*)(double)") { |t| t * t }

CArray.jit_each { out = j0.call(x) }
```

`jit_extern` compiles nothing -- Fiddle finds the address, and the kernel calls
it directly rather than reaching it per cell through Fiddle. `from:` names the
library; `nil` searches the process. `jit_function` compiles a body of your
own, callable from a kernel, from Ruby, and by a C library that knows nothing
about either -- and from another `jit_function` body. That and a function
borrowed with `jit_extern`, which the generated file declares and calls by
name, are the two things such a body may reach outside its parameters.

```ruby
values = CArray.float64(8) { |i| i }
out    = CArray.float64(8)
n      = values.elements

CArray.jit_call("void (*)(double *out, const double *values, size_t n)") {
  n.times { |i| out[i] = values[i] * 2.0 }
}
```

`jit_call` compiles the block and calls it there and then. The declaration's
parameter names are the binding: `out`, `values` and `n` are the body's
parameters and the locals around the call, so there is no argument list to keep
in step. Compiled once per call site.

A signature is written in C's own spellings: `float` and `double`, the
exact-width integers `int8_t`..`int64_t` and `uint8_t`..`uint64_t`, and the
platform's own words `size_t`, `ssize_t`, `ptrdiff_t`, `intptr_t` and
`uintptr_t`. A word is whatever the platform made it, so `size_t` computes as
a `uint64` and `size_t counts[]` takes a `uint64` array where that word is 64
bits; `uint64_t` is the spelling that says the width itself.

---

## Random numbers

```ruby
rand = CArray::Rng.new(seed: 4)

CArray.jit_for(n) { |i| out[i] = rand.random }  # one draw per cell, [0.0, 1.0)
```

The generator is CArray's, not this gem's, and there is no entry point of
this gem's own: `CArray::Rng.new` makes one and a kernel draws from it.
Five spellings, three meanings:

| | |
|---|---|
| `r.random` | a double in `[0.0, 1.0)` |
| `r.randomn` | a standard normal, which costs two draws |
| `r.bits` | the raw word a draw came from, as a `uint64` |
| `random(rng: r)`, `randomn(rng: r)` | the first two, as `a.random!(rng: r)` spells them |

The keyword forms are the only keyword arguments in the subset and the only
bare names in it that Ruby itself does not have; both are paid for reading
like the array language. All of these read one generator, so mixing them in
a kernel walks one sequence rather than several.

A normal is two draws and keeps no spare. Box-Muller classically gives two
normals for two uniforms; the second would have to live in the generator's
state between calls, and a spare held across the boundary between an array
and a kernel is a second kind of state to keep in step. Two draws apiece
costs about a nanosecond against the ten the transform itself takes, and
buys a rule with nothing behind it.

Each generator has its own state, so two in one kernel are two sequences,
and the state survives the call -- a second kernel carries on rather than
starting again. `seed:` is data the kernel is handed and not part of it, so
every seed shares one compiled kernel.

A generator is one on both sides of the compiler, so a sequence can begin in
an array and continue in a kernel:

```ruby
a.random!(rng: rand)                            # CArray fills, advancing rand
CArray.jit_for(n) { |i| b[i] = rand.random }    # the kernel takes the next draws
```

and those are the numbers one `random!` over both would have laid down.
CArray compiles the generator and hands the same text out for the kernel to
paste, so the two sides are one implementation rather than two that agree.

Which draw lands in which cell is the loop's order, which this compiler does
not fix. Where that matters -- common random numbers, antithetic variates --
fill an array with `CArray#random!` before the call and read a cell of it.
`jit_function` is the one place a draw will not go: a compiled function
takes everything through its parameters and has nowhere to keep a state, so
declare `int64_t state[4]` there and pass `rand.state`.

---

## What comes back

| Method | Returns |
|---|---|
| `fuse` | a lazy expression; assign it to materialise |
| `jit_each` | `CompiledKernel` -- the value is in the arrays it wrote |
| `jit_map` | a new `CArray`, typed from the block's value |
| `jit_for` | `CompiledKernel` |
| `jit_stencil` | `into:` when given, otherwise a new `CArray` |
| `jit_contract` | a new `CArray`, or the `CompiledKernel` when the block assigns |
| `jit_extern` | `CFunction` |
| `jit_function` | `CFunction` |
| `jit_call` | what the function answered, or `nil` where it returns `void` |

Every `CompiledKernel` answers `#c_source` with the C that ran.

## Compiler required

| | Without a C compiler |
|---|---|
| `fuse` | works -- CArray walks it, same answer |
| the six kernel forms and `jit_function` | `CArray::JIT::Unsupported` |
| `jit_call` | the same, unless a provider answers the site |
| `jit_extern` | works -- it compiles nothing |

That is what the prefix says. A block outside the subset is refused by name and
line rather than run as a Ruby loop: nobody reaches for a compiler except to
make something fast, so quietly doing the slow thing would answer a question
that was not asked.

## What gets refused

| | |
|---|---|
| `jit_for` with a block naming no index | element-wise -- that is `jit_each` |
| `jit_each` / `jit_map` with block parameters | an index means `jit_for` |
| `jit_stencil` with no array given | the arrays are arguments, not closures |
| `jit_stencil` with both `type:` and `into:` | `into:` already decides the type |
| a contraction summing an index that appears once | name the axes; with nothing named it is free |
| a left-hand axis the argument list leaves out | the list is all of the result's axes |
| an index whose axes disagree in extent | the shape check a contraction exists to do |
| an array both written and read in a contraction | a recurrence -- write it with `jit_for` |
| a block naming a construct outside the subset | refused by name and line |

## Knobs

```ruby
CArray::JIT.fastmath          #=> true: split reductions, vector math functions
CArray::JIT.fastmath = false  # the answer of the Ruby loop, in every kernel
                              # whose call does not pass `fastmath:`

CArray::JIT.cache_directory      #=> ~/.cache/carray-jit/<version>
CArray::JIT.cache_root = "tmp/jit"   # this application keeps its own
CArray::JIT.cache_entry_count
CArray::JIT.cache_byte_size
CArray::JIT.clear_cache
```

A kernel is compiled once: the shared object is cached on disk, keyed by the
generated C and the compiler that built it, so a later process finds it there.
See [Compiling, caching and inspecting](04_Compiling.md).
