package streams

import w ".."

// Common result and unit types.
Error :: w.Error
Unit :: w.Unit

// Channels and multi-channel select.
Chan :: w.Chan
chan_init :: w.chan_init
chan_make :: w.chan_make
chan_send :: w.chan_send
chan_send_deadline :: w.chan_send_deadline
chan_recv :: w.chan_recv
chan_recv_deadline :: w.chan_recv_deadline
chan_try_send :: w.chan_try_send
chan_try_recv :: w.chan_try_recv
close_channel :: w.close_channel
chan_closed :: w.chan_closed
chan_destroy :: w.chan_destroy

Select_Op :: w.Select_Op
Select_Case :: w.Select_Case
chan_select :: w.chan_select

// Streams and sink/source endpoints.
Stream :: w.Stream
Sink :: w.Sink
Source :: w.Source
stream_make :: w.stream_make
sink :: w.sink
source :: w.source
emit :: w.emit
try_emit :: w.try_emit
receive :: w.receive
try_receive :: w.try_receive
receive_many :: w.receive_many
try_receive_many :: w.try_receive_many
close_stream :: w.close_stream
stream_destroy :: w.stream_destroy
listen :: w.listen

// Host-thread MPSC dispatcher and future delivery.
Dispatcher_Callback :: w.Dispatcher_Callback
Dispatcher_Wake :: w.Dispatcher_Wake
Dispatcher_Cleanup :: w.Dispatcher_Cleanup
Dispatcher :: w.Dispatcher
dispatcher_init :: w.dispatcher_init
dispatcher_attach :: w.dispatcher_attach
dispatcher_post :: w.dispatcher_post
dispatcher_pump :: w.dispatcher_pump
dispatcher_close :: w.dispatcher_close
dispatcher_destroy :: w.dispatcher_destroy
then_on :: w.then_on
then_on_owned :: w.then_on_owned
