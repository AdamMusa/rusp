#include <ruby.h>

#ifndef TINYC_SCALE
#define TINYC_SCALE 1
#endif

static VALUE tinyc_add(VALUE self, VALUE a, VALUE b) {
  return LONG2NUM(NUM2LONG(a) + NUM2LONG(b));
}

static VALUE tinyc_scale(VALUE self, VALUE a) {
  return LONG2NUM(NUM2LONG(a) * TINYC_SCALE);
}

static VALUE tinyc_greeting(VALUE self) {
  return rb_str_new_cstr("hello from C");
}

void Init_tinyc(void) {
  VALUE m = rb_define_module("Tinyc");
  rb_define_module_function(m, "add", tinyc_add, 2);
  rb_define_module_function(m, "scale", tinyc_scale, 1);
  rb_define_module_function(m, "greeting", tinyc_greeting, 0);
}
