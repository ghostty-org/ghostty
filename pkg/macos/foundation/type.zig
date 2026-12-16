pub extern "c" fn CFRelease(*anyopaque) void;
pub extern "c" fn CFRetain(*anyopaque) void;
pub extern "c" fn CFGetRetainCount(*anyopaque) c_long;
