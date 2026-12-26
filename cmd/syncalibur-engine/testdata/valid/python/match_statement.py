def kind(value):
    match value:
        case {"type": t, **rest}:
            return t, rest
        case [first, *_]:
            return first
        case _:
            return None
