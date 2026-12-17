%%% Interface to SocketCAN
-module(n2k_socketcan).
-export([open/2, close/1, recv/1, send/2, meminfo/1]).

-include("n2k_socketcan.hrl").

-define(SOF_TS_FLAGS,
    ?SOF_TIMESTAMPING_RX_HARDWARE bor
        ?SOF_TIMESTAMPING_RX_SOFTWARE bor
        ?SOF_TIMESTAMPING_SOFTWARE bor
        ?SOF_TIMESTAMPING_RAW_HARDWARE
).

-type frame_time() :: {
    SwSec :: integer(), SwNs :: integer(), HwSec :: integer(), HwNs :: integer()
}.
-type open_opts() :: #{recv_error_frames => boolean()}.

-spec open(string(), open_opts()) -> {ok, socket:socket()} | {error, term()}.
open(IfName, Opts) ->
    maybe
        {ok, IfIdx} ?= net:if_name2index(IfName),
        {ok, S} ?= socket:open(?PF_CAN, raw, ?CAN_RAW),
        case setup_socket(S, IfIdx, Opts) of
            ok ->
                {ok, S};
            Error ->
                socket:close(S),
                Error
        end
    end.

setup_socket(S, IfIdx, Opts) ->
    maybe
        ok ?= socket:bind(S, #{family => ?PF_CAN, addr => <<0:16, IfIdx:32/native>>}),
        ok ?= socket:setopt_native(S, {socket, ?SO_TIMESTAMPING_NEW}, ?SOF_TS_FLAGS),
        ok ?= socket:setopt_native(S, {?SOL_CAN_RAW, ?CAN_RAW_RECV_OWN_MSGS}, 1),
        ok ?=
            case maps:get(recv_error_frames, Opts, false) of
                true ->
                    %% TODO: use a restrictive error mask
                    socket:setopt_native(S, {?SOL_CAN_RAW, ?CAN_RAW_ERR_FILTER}, ?CAN_EFF_MASK);
                _ ->
                    ok
            end
    end.

close(S) ->
    socket:close(S).

-spec recv(socket:socket()) ->
    {frame, {frame_time(), CanId :: non_neg_integer(), Data :: binary(), Own :: boolean()}}
    | {error_frame, {frame_time(), ErrorClass :: non_neg_integer(), Data :: binary()}}
    | {error, term()}.
recv(S) ->
    case socket:recvmsg(S) of
        {ok, #{iov := [Frame], ctrl := Ctrl, flags := Flags}} ->
            case Frame of
                <<Id:32/native, Len:8, _:3/binary, Data:Len/binary, _/binary>> ->
                    FrameTime = get_time(Ctrl),
                    if
                        Id band (?CAN_EFF_FLAG bor ?CAN_RTR_FLAG) =:= ?CAN_EFF_FLAG ->
                            CanId = Id band ?CAN_EFF_MASK,
                            Own = lists:member(confirm, Flags),
                            {frame, {FrameTime, CanId, Data, Own}};
                        Id band ?CAN_ERR_FLAG =/= 0 ->
                            %% TODO: decode of error frame
                            ErrorClass = Id band ?CAN_ERR_MASK,
                            {error_frame, {FrameTime, ErrorClass, Data}};
                        true ->
                            %% standard (11-bit) or remote frame - skip
                            recv(S)
                    end;
                _ ->
                    {error, {bad_frame, Frame}}
            end;
        Error ->
            Error
    end.

%% Note: if we add e.g., SO_RXQ_OVFL we'd get more control messages and this code must be adjusted
get_time([#{type := ?SO_TIMESTAMPING_NEW, data := TsData}]) ->
    <<SwSec:64/signed-native, SwNs:64/signed-native, _ObsoleteSetToZero:16/binary,
        HwSec:64/signed-native, HwNs:64/signed-native>> = TsData,
    {SwSec, SwNs, HwSec, HwNs};
get_time([]) ->
    {0, 0, 0, 0}.

send(S, {_Time, CanId, Data}) when
    byte_size(Data) =< 8, is_integer(CanId), CanId >= 0, CanId =< ?CAN_EFF_MASK
->
    Len = byte_size(Data),
    PadBits = (8 - Len) * 8,
    Frame = <<(CanId bor ?CAN_EFF_FLAG):32/native, Len, 0:24, Data/binary, 0:PadBits>>,
    send_frame(S, Frame, 0).

send_frame(S, Frame, N) ->
    case socket:send(S, Frame) of
        ok ->
            ok;
        {error, enobufs} when N < 15 ->
            timer:sleep(10),
            send_frame(S, Frame, N + 1);
        Error ->
            Error
    end.

meminfo(S) ->
    case socket:getopt_native(S, {socket, ?SO_MEMINFO}, 64) of
        {ok,
            <<RmemAlloc:32/native, Rcvbuf:32/native, _WmemAlloc:32/native, _Sndbuf:32/native,
                _FwdAlloc:32/native, _WmemQ:32/native, _Optmem:32/native, _Backlog:32/native,
                Drops:32/native, _/binary>>} ->
            {ok, #{rmem_alloc => RmemAlloc, rcv_buf => Rcvbuf, drops => Drops}};
        {error, _} = Error ->
            Error;
        _ ->
            {error, undefined}
    end.
