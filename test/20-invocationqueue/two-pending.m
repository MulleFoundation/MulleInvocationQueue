#import <MulleInvocationQueue/MulleInvocationQueue.h>

// This is a regression test for a bug where _setState: asserted if the queue
// started a second invocation while another one was still queued. The state
// was already MulleInvocationQueueRun and invokeNextInvocation: tried to set
// it to MulleInvocationQueueRun again.
//
// The same happens for Empty -> Empty when a queue is woken without a new
// invocation.
//
// The MessageDelegateOnExecutionThread configuration is deliberately *not*
// used, because it ORs in MulleInvocationQueueNotified and hides the bug.


@interface Foo : NSObject

@end


@implementation Foo

- (void) printUTF8String:(char *) s
{
   mulle_printf( "%s\n", s);
}

@end


int   main( int argc, const char * argv[])
{
   MulleInvocationQueue   *queue;
   NSInvocation           *invocation;
   Foo                    *foo;

#ifdef __MULLE_OBJC__
   if( mulle_objc_global_check_universe( __MULLE_OBJC_UNIVERSENAME__) != mulle_objc_universe_is_ok)
      return( 1);
#endif

   queue = [MulleInvocationQueue alloc];
   queue = [queue initWithCapacity:0
                     configuration:MulleInvocationQueueCatchesExceptions
                                   | MulleInvocationQueueTerminateWaitsForCompletion];
   queue = [queue autorelease];

   foo = [Foo instance];

   invocation = [NSInvocation mulleInvocationWithTarget:foo
                                               selector:@selector( printUTF8String:),
                                               "first"];
   [queue addInvocation:invocation];

   invocation = [NSInvocation mulleInvocationWithTarget:foo
                                               selector:@selector( printUTF8String:),
                                               "second"];
   [queue addInvocation:invocation];

   // both invocations are pending, this used to abort in _setState:
   [queue invokeNextInvocation:nil];
   [queue invokeNextInvocation:nil];

   // queue is empty now, repeated empty polls used to abort as well
   [queue invokeNextInvocation:nil];
   [queue invokeNextInvocation:nil];

   return( 0);
}
