%%% Library functions for NMEA encoding / decoding and formatting.
-module(n2k).

-export([decode_nmea_init/0, decode_nmea/2]).
-export([fmt_nmea_message/2, fmt_error/1]).
-export([encode_canid/1, decode_canid/1]).
-export([decode_string_fixed/1, decode_string_variable/1]).
-export([encode_string_variable_short_ascii/1]).
-export([fmt_ms_time/1, fmt_date/1, fmt_hex/2]).
-export([time_of_day_ms/1, utc_ms/1]).
-export([encode_nmea_message/2, encode_nmea_fast_message/3]).
-export([isoRequest/2]).

-export_type([time/0, canid/0, frame/0, message/0, data/0, dec_error/0, dec_state/0]).

-define(MS_PER_DAY, 86_400_000).

%% Time in milliseconds, in one of two forms, told apart by size:
%%   - < 86_400_000: milliseconds since midnight, date unknown (e.g.,
%%     the timestamp from a Yacht Devices gateway, or a log file).
%%     Wraps every 24 hours.
%%   - >= 86_400_000: UTC milliseconds since the Unix epoch (e.g., from
%%     a SocketCAN timestamp).
%% Use time_of_day_ms/1 and utc_ms/1 rather than inspecting the value.
-type time() :: non_neg_integer().

%% A CANID is a 29-bit number.  When decoded, it is a canid().
-type canid() ::
    {
        % 3 bits
        Pri :: integer(),
        PGN :: integer(),
        % src device of message
        Src :: byte(),
        % dst device of message, 16#ff means all
        Dst :: byte()
    }.

%% Represents one CAN frame, with additional meta data (time)
-type frame() ::
    {
        Time :: time(),
        Id :: canid(),
        % 0-8 bytes
        Data :: binary()
    }.

%% Represents one NMEA message, with additional meta data (time)
-type message() ::
    {
        Time :: time(),
        Id :: canid(),
        Data :: data()
    }.

-type data() ::
    {
        PGNName :: atom(),
        Fields :: [{FieldName :: atom(), Val :: term()}]
    }.

-type dec_error() ::
    %% the (generated) pgn decode function failed to decode the
    %% message
    {pgn_decode_error, Src :: byte(), PGN :: integer(), {
        Class :: error | exit | throw, Reason :: term(), erlang:stacktrace()
    }}
    %% a fast packet frame was received but the previous frame was
    %% not found
    | {frame_loss, Src :: byte(), PGN :: integer(), Order :: integer(), PrevIndex :: integer()}.

-opaque dec_state() :: map().

-spec decode_nmea_init() -> dec_state().
%%% Call this to get an initial decode state to pass to decode_nmea/2.
decode_nmea_init() ->
    #{}.

-spec decode_nmea(n2k:frame(), dec_state()) ->
    {true, n2k:message(), dec_state()}
    | {false, dec_state()}
    | {error, dec_error(), dec_state()}.
%% Call this repeatedly with frames and a decode state.
%% When a message has been assembled, {true, Message, State1} is
%% returned.
%% If the frame is part of a fast packet message, {false, State1} is
%% returned.
%% If there's an error, {error, DecError, State1} is returned.
decode_nmea(Frame, Map0) ->
    {Time, Id, Data} = Frame,
    {_Prio, PGN, Src, _Dst} = Id,
    case n2k_pgn:is_fast(PGN) of
        false ->
            decode_msg(Time, Id, Data, Map0);
        % complete message
        true when byte_size(Data) > 8 ->
            decode_msg(Time, Id, Data, Map0);
        true ->
            case Data of
                <<_Order:3, 0:5, PLen, PayLoad/binary>> when
                    PLen =< byte_size(PayLoad)
                ->
                    %% this is the first of the fast messages, and the
                    %% whole message fits in this frame
                    Data1 = binary_part(PayLoad, 0, PLen),
                    Map1 = maps:remove({Src, PGN}, Map0),
                    decode_msg(Time, Id, Data1, Map1);
                <<Order:3, 0:5, PLen, PayLoad/binary>> ->
                    %% this is the first of the fast messages, store
                    %% for assembly
                    P = {Order, _Index = 0, PLen - byte_size(PayLoad), [PayLoad]},
                    Map1 = maps:put({Src, PGN}, P, Map0),
                    {false, Map1};
                <<Order:3, Index:5, PayLoad/binary>> ->
                    PrevIndex = Index - 1,
                    case maps:find({Src, PGN}, Map0) of
                        {ok, {Order, PrevIndex, PLen0, Data0}} ->
                            Data1 = [PayLoad | Data0],
                            case PLen0 - byte_size(PayLoad) of
                                PLen1 when PLen1 > 0 ->
                                    P = {Order, Index, PLen1, Data1},
                                    Map1 = maps:put({Src, PGN}, P, Map0),
                                    {false, Map1};
                                _ ->
                                    %% last frame; drop the padding after
                                    %% the declared message length
                                    LastPayLoad = binary_part(PayLoad, 0, PLen0),
                                    Data2 =
                                        list_to_binary(
                                            lists:reverse([LastPayLoad | Data0])
                                        ),
                                    Map1 = maps:remove({Src, PGN}, Map0),
                                    decode_msg(Time, Id, Data2, Map1)
                            end;
                        _ ->
                            {error, {frame_loss, Src, PGN, Order, PrevIndex}, Map0}
                    end
            end
        %        unknown ->
        %            Message = {Time, Id,
        %                      {unknown, [{unknown, binary_to_list(Data)}]}},
        %            {true, Message, Map0}
    end.

decode_msg(Time, Id, Data, Map) ->
    {_Prio, PGN, Src, _Dst} = Id,
    try
        Message = {Time, Id, n2k_pgn:decode(PGN, Data)},
        {true, Message, Map}
    catch
        Class:Reason:Stacktrace ->
            {error, {pgn_decode_error, Src, PGN, {Class, Reason, Stacktrace}}, Map}
    end.

-spec fmt_error(dec_error()) -> io_lib:chars().
fmt_error({frame_loss, Src, PGN, Order, PrevIndex}) ->
    io_lib:format(
        "warning: pgn ~w:~w, order ~w, frame lost ~w\n",
        [Src, PGN, Order, PrevIndex]
    );
fmt_error({pgn_decode_error, Src, PGN, {Class, Reason, _Stacktrace}}) ->
    io_lib:format(
        "warning: pgn ~w:~w, could not decode: ~w:~0P\n",
        [Src, PGN, Class, Reason, 10]
    ).

% Reserved bit in CAN header. Always 0 in NMEA2000.
-define(R1, 0).

-spec encode_canid(canid()) -> integer().
encode_canid({Pri, PGN, Src, Dst}) ->
    PF = (PGN bsr 8) band 16#ff,
    if
        PF < 240 ->
            %% PDU 1 - destination addressable
            <<ID:29>> = <<Pri:3, ?R1:1, (PGN bsr 8):9, Dst:8, Src:8>>,
            ID;
        true ->
            %% PDU 2 - destination global
            <<ID:29>> = <<Pri:3, ?R1:1, PGN:17, Src:8>>,
            ID
    end.

-spec decode_canid(integer()) -> canid().
decode_canid(CanId) ->
    case <<CanId:29>> of
        <<Pri:3, _R1:1, DP:1, PF:8, Dst:8, Src:8>> when PF < 240 ->
            %% PDU 1 - destination addressable
            PGN = (DP bsl 16) + (PF bsl 8),
            {Pri, PGN, Src, Dst};
        <<Pri:3, _R1:1, PGN:17, Src:8>> ->
            %% PDU 2 - destination global
            {Pri, PGN, Src, 16#ff}
    end.

%% string_fixed is N2K type DF63
decode_string_fixed(<<>>) ->
    <<>>;
decode_string_fixed(Bin) ->
    case binary:last(Bin) of
        0 ->
            %% remove all fill chars - can't use NUL in re:run :(
            %% we assume that 0 isn't used in the middle of the string...
            [Bin0 | _] = string:split(Bin, <<0>>),
            Bin0;
        Ch when Ch == 16#ff; Ch == $\s; Ch == $@ ->
            %% remove all fill chars
            %% we assume that Ch isn't used in the middle of the string...
            {match, [{Pos, _End}]} = re:run(Bin, [Ch, $+, $$]),
            %% some devices send both these fill chars AND terminating NUL...
            decode_string_fixed(binary:part(Bin, 0, Pos));
        _ ->
            Bin
    end.

% UTF-16
-define(CTRL_UNICODE, 0).
% actually, latin-1
-define(CTRL_ASCII, 1).

%% string_variable is N2K type DF50/DF51
decode_string_variable(<<?CTRL_ASCII, Str/binary>>) ->
    Str;
decode_string_variable(<<?CTRL_UNICODE, Str/binary>>) ->
    unicode:characters_to_binary(Str, {utf16, little}, utf8);
decode_string_variable(Bin) ->
    Bin.

encode_string_variable_short_ascii(Str) ->
    Len = byte_size(Str),
    <<Len, ?CTRL_ASCII, Str/binary>>.

-spec encode_nmea_message(canid(), binary()) ->
    {integer(), binary()}.
%% encode a message into a frame.
encode_nmea_message(CanId, Data) ->
    CanIdInt = encode_canid(CanId),
    {CanIdInt, Data}.

-spec encode_nmea_fast_message(canid(), binary(), integer()) ->
    {integer(), [binary()]}.
%% encode a fast message into a list of frames
%% Order is a integer (counter) 0..7
encode_nmea_fast_message(CanId, Data, Order) ->
    CanIdInt = encode_canid(CanId),
    {CanIdInt, mk_fast_frames(Order, Data)}.

mk_fast_frames(Order, Payload) ->
    PLen = byte_size(Payload),
    if
        PLen =< 6 ->
            [<<Order:3, 0:5, PLen, Payload/binary>>];
        true ->
            Data = binary_part(Payload, 0, 6),
            [
                <<Order:3, 0:5, PLen, Data/binary>>
                | mk_fast_frames(Order, 1, 6, PLen, Payload)
            ]
    end.

mk_fast_frames(Order, Index, Pos, PLen, Payload) ->
    if
        (Pos + 7) >= PLen ->
            %% last frame
            Data = binary_part(Payload, Pos, (PLen - Pos)),
            [<<Order:3, Index:5, Data/binary>>];
        true ->
            Data = binary_part(Payload, Pos, 7),
            [
                <<Order:3, Index:5, Data/binary>>
                | mk_fast_frames(Order, Index + 1, Pos + 7, PLen, Payload)
            ]
    end.

-spec fmt_nmea_message(message(), boolean()) -> iodata().
fmt_nmea_message({Time, {Pri, PGN, Src, Dst}, {MsgName, Fields}}, Pretty) ->
    Fs =
        try
            [fmt_field(MsgName, F, Fields, Pretty) || F <- Fields]
        catch
            _:_X:S ->
                io:format("**ERROR: ~p\n~p\n", [_X, S]),
                [io_lib:format("** FIELDS: ~p", [Fields])]
        end,
    [
        fmt_ms_time(Time),
        io_lib:format(
            " ~w ~3w ~3w ~6w ~w:",
            [Pri, Src, Dst, PGN, MsgName]
        ),
        string:join(Fs, "; "),
        $\n
    ].

-spec time_of_day_ms(time()) -> non_neg_integer().
%% Milliseconds since midnight (UTC, if the time is absolute).
time_of_day_ms(Time) ->
    Time rem ?MS_PER_DAY.

-spec utc_ms(time()) -> {ok, non_neg_integer()} | undefined.
%% UTC milliseconds since the Unix epoch, if the time is absolute.
utc_ms(Time) when Time >= ?MS_PER_DAY ->
    {ok, Time};
utc_ms(_) ->
    undefined.

fmt_ms_time(Milliseconds) ->
    Ms = Milliseconds rem 1000,
    R0 = Milliseconds div 1000,
    Sec = R0 rem 60,
    R1 = R0 div 60,
    Min = R1 rem 60,
    R2 = R1 div 60,
    Hr = R2 rem 24,
    io_lib:format(
        "~2.2.0w:~2.2.0w:~2.2.0w.~3.3.0w",
        [Hr, Min, Sec, Ms]
    ).

fmt_date({Y, M, D}) ->
    io_lib:format(
        "~4.4.0w-~2.2.0w-~2.2.0w",
        [Y, M, D]
    ).

fmt_time(VInt, Decimals) when Decimals =:= undefined ->
    %% e.g. totalEngineHours; print the number of seconds
    integer_to_list(VInt);
fmt_time(VInt, Decimals) ->
    %% pad with zeros so that there is at least one digit before the
    %% decimals, e.g. 0 with 3 decimals is "0000" (0.000 s)
    V0 = integer_to_list(VInt),
    V = lists:duplicate(max(0, Decimals + 1 - length(V0)), $0) ++ V0,
    try
        MsStr =
            if
                Decimals > 0 ->
                    [
                        $.
                        | lists:sublist(
                            V,
                            length(V) - (Decimals - 1),
                            Decimals
                        )
                    ];
                true ->
                    ""
            end,
        SStr =
            if
                Decimals > 0 ->
                    lists:sublist(V, length(V) - Decimals);
                true ->
                    V
            end,
        S = list_to_integer(SStr),
        Sec = S rem 60,
        R1 = S div 60,
        Min = R1 rem 60,
        R2 = R1 div 60,
        Hr = R2 rem 24,
        io_lib:format(
            "~2.2.0w:~2.2.0w:~2.2.0w~s",
            [Hr, Min, Sec, MsStr]
        )
    catch
        _:_ ->
            V
    end.

fmt_hex(<<X>>, _) ->
    [hex(X bsr 4), hex(X)];
fmt_hex(<<X, Bin/binary>>, Separator) ->
    [hex(X bsr 4), hex(X), Separator | fmt_hex(Bin, Separator)].

hex(X) ->
    element((X band 15) + 1, {$0, $1, $2, $3, $4, $5, $6, $7, $8, $9, $A, $B, $C, $D, $E, $F}).

fmt_field(MsgName, {Name, Val}, Fields, Pretty) ->
    [atom_to_list(Name), " = ", fmt_val(MsgName, Name, Val, Fields, Pretty)].

fmt_val(_MsgName, _Name, Val, _Fields, _) when is_atom(Val) ->
    atom_to_list(Val);
fmt_val(MsgName, Name, Val, Fields, Pretty) ->
    case n2k_pgn:type_info(MsgName, Name) of
        {int, Resolution, Decimals, Units} ->
            case Units of
                d ->
                    Date =
                        calendar:gregorian_days_to_date(
                            calendar:date_to_gregorian_days({1970, 1, 1}) + Val
                        ),
                    fmt_date(Date);
                s when Decimals =:= undefined ->
                    fmt_time(Val, Decimals);
                s when Decimals < 0 ->
                    %% e.g. resolution 60 (minutes); print as h:m:s
                    fmt_time(round(Val * Resolution), 0);
                s ->
                    %% scale to units of 10^-Decimals s, since the
                    %% resolution can be e.g. 0.005
                    fmt_time(
                        round(Val * Resolution * math:pow(10, Decimals)),
                        Decimals
                    );
                'K' ->
                    ValC = Val * Resolution - 273.15,
                    [
                        io_lib:format("~.*f", [Decimals, ValC]),
                        " C"
                    ];
                'Pa' ->
                    ValBar = Val * Resolution / 100000,
                    [
                        io_lib:format("~.3f", [ValBar]),
                        " bar"
                    ];
                rad ->
                    io_lib:format(
                        "~.1f deg",
                        [Val * Resolution * 180 / math:pi()]
                    );
                'rad/s' ->
                    io_lib:format(
                        "~.1f deg/s",
                        [Val * Resolution * 180 / math:pi()]
                    );
                _ when Decimals /= undefined, Decimals > 0 ->
                    [
                        io_lib:format("~.*f", [Decimals, Val * Resolution]),
                        fmt_units(Units)
                    ];
                _ when Decimals /= undefined, Decimals < 0 ->
                    [
                        io_lib:format("~p", [Val * Resolution]),
                        fmt_units(Units)
                    ];
                _ ->
                    [io_lib:format("~p", [Val]), fmt_units(Units)]
            end;
        {float, Units} ->
            [io_lib:format("~.5f", [Val]), fmt_units(Units)];
        {enums, Enums} ->
            case lists:keyfind(Val, 2, Enums) of
                {Str, _} ->
                    Str;
                _ ->
                    integer_to_list(Val)
            end;
        {enums, OtherFieldId, Enums} ->
            case proplists:get_value(OtherFieldId, Fields) of
                undefined ->
                    integer_to_list(Val);
                OtherVal ->
                    case lists:keyfind({OtherVal, Val}, 2, Enums) of
                        {Str, _} ->
                            Str;
                        _ ->
                            integer_to_list(Val)
                    end
            end;
        {bits, _Bits} ->
            %% FIXME: NYI.  loop over all bits and see which ones are set
            %% in Val.
            integer_to_list(Val);
        _ ->
            case n2k_pgn:erlang_module(MsgName) of
                false when is_binary(Val) ->
                    ValL = binary_to_list(Val),
                    case printable_list(ValL) of
                        true ->
                            [$", ValL, $"];
                        false when Pretty ->
                            pr(Val);
                        false ->
                            io_lib:format("~999p", [Val])
                    end;
                false ->
                    io_lib:format("~999p", [Val]);
                {true, Mod} ->
                    Mod:format_val(MsgName, Name, Val, Fields)
            end
    end.

printable_list(L) ->
    lists:all(fun(Ch) -> Ch >= 32 end, L) andalso io_lib:printable_list(L).

fmt_units(undefined) ->
    "";
fmt_units(Units) ->
    [$\s | atom_to_list(Units)].

-define(is_pr(Ch),
    ((Ch) == 32 orelse
        ((Ch) >= 48 andalso (Ch) =< 57) orelse
        ((Ch) >= 65 andalso (Ch) =< 122))
).
-define(tr(Ch),
    if
        (Ch) == 32 -> $.;
        true -> Ch
    end
).

pr(<<>>) ->
    "<<>>";
pr(Bin) ->
    ["<<", pr0(Bin), ">>"].

pr0(<<A, B, C, Rest/binary>>) when ?is_pr(A), ?is_pr(B), ?is_pr(C) ->
    [$", ?tr(A), ?tr(B), ?tr(C) | pr1(Rest)];
pr0(<<A>>) ->
    [integer_to_list(A)];
pr0(<<A, Rest/binary>>) ->
    [integer_to_list(A), $, | pr0(Rest)].

pr1(<<A>>) when ?is_pr(A) ->
    [?tr(A), $"];
pr1(<<A, Rest/binary>>) when ?is_pr(A) ->
    [?tr(A) | pr1(Rest)];
pr1(Bin) ->
    [$", $, | pr0(Bin)].

-spec isoRequest(PGN :: integer(), Dst :: byte()) -> frame().
isoRequest(PGN, Dst) ->
    CanId = {_Pri = 4, 59904, _Src = 95, Dst},
    Data = <<PGN:24/little-unsigned>>,
    {-1, CanId, Data}.
