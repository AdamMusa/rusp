#include <ruby.h>

static VALUE needsgvl_current(VALUE self) {
  return rb_fiber_current();
}

void Init_needsgvl(void) {
  VALUE m = rb_define_module("Needsgvl");
  rb_define_module_function(m, "current", needsgvl_current, 0);
}
