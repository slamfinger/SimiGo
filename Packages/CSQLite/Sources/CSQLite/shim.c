// The target exists to expose sqlite3 to Swift through a module map. Xcode
// links one merged object per C target, so a header-only target leaves
// `CSQLite.o` missing; this translation unit keeps the target real.
#include "shim.h"
