//! Private default getter domain: one emitted runtime helper artifact instance.
//! Keys are compiler-owned provider output paths relative to that helper.
//! No classification of public export objects or host filename API is involved.
pub const source =
    \\var __pmDefault = (function () {
    \\  var readers = Object.create(null);
    \\  var namespaces = Object.create(null);
    \\  return function (value, getter, key, lookup) {
    \\    if (arguments.length === 3) {
    \\      readers[key] = getter;
    \\      delete namespaces[key];
    \\      return value;
    \\    }
    \\    if (lookup === 1) {
    \\      if (!namespaces[key]) {
    \\        var namespace = Object.create(null);
    \\        Object.defineProperty(namespace, "default", { enumerable: true, get: readers[key] || function () { return value; } });
    \\        namespaces[key] = namespace;
    \\      }
    \\      return namespaces[key];
    \\    }
    \\    return readers[key] || function () { return value; };
    \\  };
    \\})();
;
