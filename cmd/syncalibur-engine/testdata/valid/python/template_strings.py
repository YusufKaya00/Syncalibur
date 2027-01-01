from string.templatelib import Template


def query(table: str) -> Template:
    return t"SELECT * FROM {table}"


try:
    query("x")
except ValueError, TypeError:
    pass
