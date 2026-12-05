require_relative "test_helper"
require "tmpdir"
require "rbconfig"
require "open3"

class TestCache < Minitest::Test

  def setup
    @directory = Dir.mktmpdir("carray-jit-test-")
    @previous = ENV["CARRAY_JIT_CACHE"]
    ENV["CARRAY_JIT_CACHE"] = @directory
    CArray::JIT.clear_registry
  end

  def teardown
    ENV["CARRAY_JIT_CACHE"] = @previous
    FileUtils.remove_entry(@directory)
    CArray::JIT.clear_registry
  end

  def unique_source
    # A fresh constant keeps this run from colliding with a cached object.
    "->(i) { a[i] = a[i-1] * #{rand} }"
  end

  def test_second_compilation_reuses_the_shared_object
    source = unique_source
    first = compile_kernel(source)
    assert(first.compiled, "the first build should invoke the compiler")

    CArray::JIT.clear_registry
    second = compile_kernel(source, arrays: { :a => "float64" })
    refute(second.compiled, "the second build should reuse the cached object")
  end

  # Two threads compiling the same kernel used to be two clangs writing one
  # staging file, and whichever renamed first left the other renaming a path
  # that was gone -- a bare Errno::ENOENT, out of three threads in four.
  # Builds are serialised in a process, so the second thread finds the object
  # the first left and compiles nothing.
  def test_threads_compiling_one_kernel_build_it_once
    source = unique_source
    CArray::JIT.clear_registry
    errors = []
    built = []
    lock = Mutex.new
    4.times.map {
      Thread.new do
        begin
          kernel = compile_kernel(source, arrays: { :a => "float64" })
          lock.synchronize { built << kernel.compiled }
        rescue Exception => error
          lock.synchronize { errors << error }
        end
      end
    }.each(&:join)
    assert_empty(errors.map { |error| "#{error.class}: #{error.message}" })
    assert_equal(4, built.size)
    assert_equal(1, built.count(true), "one thread builds and the rest reuse")

    array = CArray.float64(3)
    array[0] = 1.0
    CArray::JIT.clear_registry
    kernel = compile_kernel(source, arrays: { :a => "float64" })
    refute(kernel.compiled, "the object the threads left is the one on disk")
  end

  # The lock spares a second build; it is not what keeps two builds apart.
  # Every build stages under a name of its own, so builds that meet --
  # threads past the lock, or Ractors, which cannot reach it -- each publish
  # a whole object and none renames a path another already took.
  def test_builds_that_meet_do_not_collide
    source = "double carray_jit_meet (void) { return #{rand}; }\n"
    errors = []
    built = []
    lock = Mutex.new
    4.times.map {
      Thread.new do
        begin
          handle, = CArray::JIT::Compiler.build_locked(source, "carray_jit_meet")
          lock.synchronize { built << handle }
        rescue Exception => error
          lock.synchronize { errors << error }
        end
      end
    }.each(&:join)
    assert_empty(errors.map { |error| "#{error.class}: #{error.message}" })
    assert_equal(4, built.size)
    leaf = File.dirname(Dir[File.join(@directory, "**", "*.c")].first)
    assert_equal([".c", CArray::JIT::Compiler.send(:shared_object_suffix)].sort,
                 Dir.children(leaf).map { |name| File.extname(name) }.sort,
                 "one source and one object, and no staging file left over")
  end

  def test_registry_returns_the_same_kernel_within_a_process
    source = unique_source
    first = compile_kernel(source, arrays: { :a => "float64" })
    second = compile_kernel(source, arrays: { :a => "float64" })
    assert_same(first, second)
  end

  # A compiled function is kept in memory beside the kernels, and clearing
  # the registry is a promise that the next call starts from the disk.
  def test_clearing_the_registry_forgets_compiled_functions
    first = CArray.jit_function("double (*)(double)") { |x| x * x + 1.0 }
    CArray::JIT.clear_registry
    second = CArray.jit_function("double (*)(double)") { |x| x * x + 1.0 }
    refute_same(first, second)
    assert_in_delta(5.0, second.call(2.0))
  end

  def test_storage_type_is_part_of_the_key
    source = unique_source
    double_kernel = compile_kernel(source, arrays: { :a => "float64" })
    float_kernel = compile_kernel(source, arrays: { :a => "float32" })
    refute_same(double_kernel, float_kernel)
    assert_includes(double_kernel.c_source, "(double *)")
    assert_includes(float_kernel.c_source, "(float *)")
  end

  def test_capture_types_are_part_of_the_key
    source = "->(i) { a[i] = c * a[i-1] }"
    with_float = compile_kernel(source, scalars: { :c => 2.0 })
    with_integer = compile_kernel(source, arrays: { :a => "float64" }, scalars: { :c => 2 })
    refute_same(with_float, with_integer)
    assert_includes(with_float.c_source, "double c")
    assert_includes(with_integer.c_source, "int64_t c")
  end

  def test_cache_directory_holds_source_alongside_object
    compile_kernel(unique_source, arrays: { :a => "float64" })
    leaf = CArray::JIT.cache_directory
    assert_equal(1, Dir[File.join(leaf, "*.c")].size)
    refute_empty(Dir[File.join(leaf, "*.bundle")] + Dir[File.join(leaf, "*.so")])
  end

  # Kernels from another version or architecture cannot be reused, so they
  # live in their own directory rather than sharing the cache budget.  CArray's
  # version is in the name for a reason of its own: a kernel is handed CArray's
  # memory, on layouts CArray decides, so one compiled against one version and
  # run against the next would answer wrongly rather than fail to load.
  def test_cache_is_split_by_version_and_architecture
    leaf = CArray::JIT.cache_directory
    assert_equal(@directory, CArray::JIT.cache_root)
    assert_equal(File.join(@directory,
                           "#{CArray::JIT::VERSION}-carray#{CArray::VERSION}-" \
                           "#{RbConfig::CONFIG['arch']}"),
                 leaf)
  end

  # The command that looks after the cache loads the compiler and nothing else,
  # so that a cache can be cleared when CArray itself will not load.  It has to
  # arrive at the same directory all the same, which it does by asking RubyGems
  # for the version a `require` would have activated.
  def test_the_carray_version_is_reachable_without_the_extension
    tag = `#{Gem.ruby} #{File.expand_path("../bin/carray-jit", __dir__)}`
    assert_predicate($?, :success?)
    assert_includes(tag, CArray::JIT::Compiler.environment_tag)
  end

  # A checkout on the load path answers with its own `version.h`, read beside
  # the extension a `require` would find first -- not the installed gem's
  # version, which was what the command said when the two differed.
  def test_a_checkout_on_the_load_path_names_its_own_version
    Dir.mktmpdir do |tree|
      extension = File.join(tree, "carray_ext.#{RbConfig::CONFIG['DLEXT']}")
      File.write(extension, "")
      File.write(File.join(tree, "version.h"),
                 "#define CA_VERSION \"9.8.7\"\n#define CA_VERSION_CODE 90807\n")
      $LOAD_PATH.unshift(tree)
      begin
        assert_equal("9.8.7", CArray::JIT::Compiler.checkout_carray_version)
      ensure
        $LOAD_PATH.delete(tree)
      end
    end
  end

  # An installed gem keeps `version.h` in `ext/` and the extension in `lib/`,
  # so finding the extension alone is not taken for a checkout.
  def test_an_extension_without_a_version_header_is_not_a_checkout
    Dir.mktmpdir do |lib|
      File.write(File.join(lib, "carray_ext.#{RbConfig::CONFIG['DLEXT']}"), "")
      $LOAD_PATH.unshift(lib)
      begin
        assert_nil(CArray::JIT::Compiler.checkout_carray_version)
      ensure
        $LOAD_PATH.delete(lib)
      end
    end
  end

  # Everything compiled here takes `-march=native` from CArray: with it
  # where CArray was built with it, without it where CArray was built
  # without.
  def test_the_flags_follow_carray_on_march_native
    built_native = CArray::BUILD_FLAGS.split.include?("-march=native")
    expected = ENV["CARRAY_MARCH_NATIVE"] != "0" && built_native
    assert_equal(expected, CArray::JIT::Compiler::FLAGS.include?("-march=native"))
    assert_equal(expected, CArray::JIT::Expression::FLAGS.include?("-march=native"))
  end

  # And `CARRAY_MARCH_NATIVE=0`, the variable CArray reads when it is built,
  # leaves it out whatever CArray has.  The variable is read when the gem is
  # loaded, so this asks a child process.
  def test_march_native_can_be_left_out
    program = 'require "carray/jit"; ' \
              'puts CArray::JIT::Compiler::FLAGS.join(" "); ' \
              'puts CArray::JIT::Expression::FLAGS.join(" ")'
    output, status = Open3.capture2e({ "CARRAY_MARCH_NATIVE" => "0" },
                                     RbConfig.ruby, "-W0", *$LOAD_PATH.flat_map { |path| ["-I", path] },
                                     "-e", program)
    assert status.success?, output
    kernel_flags, expression_flags = output.lines.map(&:split)
    refute_includes(kernel_flags, "-march=native")
    refute_includes(expression_flags, "-march=native")
    assert_includes(kernel_flags, "-fno-math-errno")
    assert_includes(expression_flags, "-fno-math-errno")
  end

  # `-march=native` names a target the flag's own text does not carry, and
  # `arch` is too coarse to stand in for it -- `x86_64-linux` spans machines
  # that differ only in which instructions exist.  So what the compiler
  # actually chose goes into the key.
  def test_a_native_target_is_part_of_the_key
    compiler = CArray::JIT::Compiler
    native = compiler.send(:probe_macros, compiler.compiler_command, ["-march=native"])
    skip "this compiler will not report its predefined macros" unless native

    source = unique_source
    plain = compiler.digest(source, ["-O2"])
    with_native = compiler.digest(source, ["-O2", "-march=native"])
    refute_equal(plain, with_native)

    # And the identity is the target's, not the flag's spelling: a named
    # target that resolves elsewhere keys differently.
    assert_equal("", compiler.send(:target_identity, ["-O2"]),
                 "a flag set with no native target costs nothing to key")
    refute_empty(compiler.send(:target_identity, ["-O2", "-march=native"]))
  end

end
