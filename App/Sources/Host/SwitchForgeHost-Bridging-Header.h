#import <UIKit/UIKit.h>
#import "DmIOS-Bridging-Header.h"

int dm_ios_main(void);
UIViewController *front_ios_root(void);
int front_ios_boot_ok(void);
const char *front_ios_boot_message(void);
const char *front_ios_device_check(void);
const char * _Nullable sf_loaded_module_index(uint32_t * _Nonnull count);
const char * _Nullable sf_loaded_module_index_summary(uint32_t * _Nonnull version,
                                                     uint32_t * _Nonnull modules,
                                                     uint32_t * _Nonnull gates);
