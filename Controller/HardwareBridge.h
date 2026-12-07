#include <stdbool.h>
#include "../Sources/FanRead.h"
typedef struct {
    int mode, minimum, maximum, target;
    double measured, peak;
} ScopeHardwareReading;
bool scope_hardware_read(ScopeHardwareReading *result);
bool scope_hardware_claim(int expected_auto_target, int requested);
bool scope_hardware_adjust(int previous_target, int requested);
bool scope_hardware_automatic(int last_target);
