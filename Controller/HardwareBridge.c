// Private in-process bridge for the future signed helper, not a CLI or IPC.
#define FANSCOPE_ENABLE_ATTENDED_HARDWARE 1
#define main scope_unused_attended_entry
#include "Controller.c"
#undef main
#include "HardwareBridge.h"

static bool expected_model(void) {
    char name[32]={0};
    size_t n=sizeof name;
    return sysctlbyname("hw.model",name,&n,NULL,0)==0 && strcmp(name,"Mac16,10")==0;
}
static bool recent(Reading *r) { return expected_model() && real_sample(r); }
// Range and ownership checks only. Whether a target is wise is decided by the Swift policy.
static bool bounded(Reading r,int target) {
    return usable(r) && target >= r.min && target <= r.max;
}
bool scope_hardware_read(ScopeHardwareReading *result) {
    Reading r;
    if (!result || !recent(&r) || !isfinite(r.mode) || r.mode < 0 || r.mode > 255 ||
        !isfinite(r.target) || r.target < 0 || r.target > 7000 ||
        !isfinite(r.min) || !isfinite(r.max) || r.min < 500 || r.max > 7000 || r.min >= r.max ||
        !isfinite(r.rpm) || r.rpm < 0 || r.rpm > r.max + 250) return false;
    *result=(ScopeHardwareReading){(int)r.mode,(int)r.min,(int)r.max,(int)lround(r.target),r.rpm,r.hottest};
    return true;
}
bool scope_hardware_claim(int expected_auto_target,int requested) {
    Reading r;
    if (geteuid()!=0 || !recent(&r) || !automated(r.mode) ||
        fabs(r.target-expected_auto_target)>2 || !bounded(r,requested)) return false;
    Device d={real_sample,real_mode,real_target};
    if (enter(d,requested)) return true;
    // A rejected command may have entered Manual. Return it to Automatic here
    // and let the helper's durable recovery handle any loss of the process.
    Reading after;
    if (recent(&after) && after.mode==1 &&
        (fabs(after.target-requested)<=2 || fabs(after.target-expected_auto_target)<=2)) (void)restore(d);
    return false;
}
bool scope_hardware_adjust(int previous_target,int requested) {
    Reading r;
    if (geteuid()!=0 || !recent(&r) || r.mode!=1 ||
        fabs(r.target-previous_target)>2 || !bounded(r,requested)) return false;
    return command((Device){real_sample,real_mode,real_target},requested);
}
bool scope_hardware_automatic(int last_target) {
    Reading r;
    if (geteuid()!=0 || !recent(&r)) return false;
    if (automated(r.mode)) return true;
    if (r.mode!=1 || fabs(r.target-last_target)>2) return false;
    return restore((Device){real_sample,real_mode,real_target});
}
