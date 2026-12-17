%% Tests for n2k_socketcan against a virtual CAN interface.
%%
%% Needs vcan0 and can-utils (cansend, candump):
%%
%%   sudo modprobe vcan
%%   sudo ip link add vcan0 type vcan
%%   sudo ip link set vcan0 up
%%
%% Run with: make eunit t=n2k_socketcan_tests

-module(n2k_socketcan_tests).
-include_lib("eunit/include/eunit.hrl").

-define(IF, "vcan0").

socketcan_test_() ->
    case net:if_name2index(?IF) of
        {ok, _} ->
            {setup, fun keeper_open/0, fun close/1,
                {foreach, fun open/0, fun close/1, [
                    fun recv_from_cansend/1,
                    fun recv_short_and_empty/1,
                    fun recv_skips_standard_and_remote/1,
                    fun send_is_echoed_as_own/1,
                    fun send_seen_by_candump/1,
                    fun send_rejects_bad_frames/1,
                    fun meminfo_initial/1
                ]}};
        {error, _} ->
            fun() ->
                error(
                    {no_vcan0,
                        "sudo ip link add vcan0 type vcan && "
                        "sudo ip link set vcan0 up"}
                )
            end
    end.

%% The kernel turns on software receive timestamps in a deferred work
%% item when the first socket asks for them, so frames received right
%% after that can lack a stamp.  This socket stays open for the whole
%% run, so the stamps are on when the tests' own sockets are opened.
keeper_open() ->
    S = open(),
    timer:sleep(100),
    S.

open() ->
    {ok, S} = n2k_socketcan:open(?IF, #{recv_error_frames => true}),
    S.

close(S) ->
    n2k_socketcan:close(S).

cansend(Frame) ->
    ?assertEqual("", os:cmd("cansend " ?IF " " ++ Frame ++ " 2>&1")).

%% A frame from another socket: right ID, data and timestamps, not own.
recv_from_cansend(S) ->
    ?_test(begin
        cansend("18EEFF00#0102030405060708"),
        {frame, {{SwSec, SwNs, HwSec, HwNs}, CanId, Data, Own}} =
            n2k_socketcan:recv(S),
        ?assertEqual(16#18EEFF00, CanId),
        ?assertEqual(<<1, 2, 3, 4, 5, 6, 7, 8>>, Data),
        ?assertEqual(false, Own),
        %% software stamp close to now, no hardware stamp on vcan
        Now = os:system_time(second),
        ?assert(SwSec > Now - 5 andalso SwSec =< Now),
        ?assert(SwNs >= 0 andalso SwNs < 1000000000),
        ?assertEqual({0, 0}, {HwSec, HwNs})
    end).

%% Data shorter than 8 bytes is not padded on receive.
recv_short_and_empty(S) ->
    ?_test(begin
        cansend("0CF00400#AABB"),
        cansend("0CF00401#"),
        ?assertMatch({frame, {_, 16#0CF00400, <<16#AA, 16#BB>>, false}}, n2k_socketcan:recv(S)),
        ?assertMatch({frame, {_, 16#0CF00401, <<>>, false}}, n2k_socketcan:recv(S))
    end).

%% Standard (11-bit) and remote frames are skipped.
recv_skips_standard_and_remote(S) ->
    ?_test(begin
        cansend("123#11"),
        cansend("18EEFF04#R"),
        cansend("18EEFF03#22"),
        ?assertMatch({frame, {_, 16#18EEFF03, <<16#22>>, false}}, n2k_socketcan:recv(S))
    end).

%% Our own frames come back, flagged as own.
send_is_echoed_as_own(S) ->
    ?_test(begin
        ?assertEqual(ok, n2k_socketcan:send(S, {undefined, 16#09F80101, <<1, 2, 3>>})),
        ?assertMatch({frame, {_, 16#09F80101, <<1, 2, 3>>, true}}, n2k_socketcan:recv(S))
    end).

%% Another socket sees exactly what we sent.  candump needs a moment
%% to bind, so keep sending until it has seen one frame.
send_seen_by_candump(S) ->
    {timeout, 10,
        ?_test(begin
            Self = self(),
            Cmd = "timeout 5 candump -L -n 1 " ?IF ",18EEFF02:1FFFFFFF 2>&1",
            Pid = spawn_link(fun() -> Self ! {candump, os:cmd(Cmd)} end),
            Out = send_until_dumped(S, Pid, 100),
            ?assertNotEqual(nomatch, string:find(Out, ?IF " 18EEFF02#0102030405060708"))
        end)}.

send_until_dumped(_S, _Pid, 0) ->
    error(candump_saw_nothing);
send_until_dumped(S, Pid, N) ->
    ok = n2k_socketcan:send(S, {undefined, 16#18EEFF02, <<1, 2, 3, 4, 5, 6, 7, 8>>}),
    receive
        {candump, Out} -> Out
    after 50 ->
        send_until_dumped(S, Pid, N - 1)
    end.

send_rejects_bad_frames(S) ->
    [
        ?_assertError(function_clause, n2k_socketcan:send(S, {undefined, 1, <<0:72>>})),
        ?_assertError(function_clause, n2k_socketcan:send(S, {undefined, 16#20000000, <<>>}))
    ].

meminfo_initial(S) ->
    ?_test(begin
        {ok, #{drops := Drops, rcv_buf := RcvBuf, rmem_alloc := RmemAlloc}} =
            n2k_socketcan:meminfo(S),
        ?assertEqual(0, Drops),
        ?assertEqual(0, RmemAlloc),
        ?assert(RcvBuf > 0)
    end).
