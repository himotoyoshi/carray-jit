Gem::Specification.new do |spec|
  spec.name        = "carray-jit"
  spec.version     = File.read(File.expand_path("lib/carray/jit/version.rb", __dir__))[/VERSION\s*=\s*"([^"]+)"/, 1]
  spec.summary     = "JIT compilation of CArray kernels written in Ruby"
  spec.description = <<~TEXT
    Write the loop in Ruby, and it runs at the speed of C -- one to two orders
    of magnitude faster than interpreted. It is for what a CArray expression
    cannot say: a cell that reaches its neighbours, a recurrence, a loop
    written out. What may be in a block is a subset of Ruby, and a C compiler
    has to be present at run time.
  TEXT
  spec.authors     = ["himotoyoshi"]
  spec.email       = ["himotoyoshi@users.noreply.github.com"]
  spec.license     = "MIT"
  spec.homepage    = "https://github.com/himotoyoshi/carray-jit"

  spec.required_ruby_version = ">= 3.2.0"

  spec.files = Dir[
    "lib/**/*.rb",
    "bin/*",
    "examples/**/*.rb",
    "examples/README.md",
    "README.md",
    "CHANGELOG.md",
    "docs/*.md",
    "LICENSE",
    "carray-jit.gemspec",
    ".yardopts",
  ]
  spec.require_paths = ["lib"]
  spec.bindir        = "bin"
  spec.executables   = ["carray-jit"]

  # The floor is the first CArray whose surface this release uses.  The
  # ceiling is the next minor: this gem reaches into CArray below its public
  # methods (the expression tree, the address basis, the generator's source),
  # and those may change with a minor version of CArray.
  spec.add_dependency "carray", ">= 3.1.0", "< 3.2"
  # The block reader requires prism.  Ruby ships it from 3.3; on Ruby 3.2 it
  # is a gem to install.  CArray depends on it too, with the same floor.
  spec.add_dependency "prism", ">= 1.0"
  # fiddle ships as a bundled gem; depend on it explicitly so Ruby 3.5+ resolves it.
  # 1.1.1, which Ruby 3.2 ships, is the first with TYPE_UCHAR and the other
  # unsigned types.
  spec.add_dependency "fiddle", ">= 1.1.1"
end
