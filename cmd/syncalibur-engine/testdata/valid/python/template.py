import {{ cookiecutter.package_name }}

{% if cookiecutter.use_cli %}
from {{ cookiecutter.package_name }}.cli import main
{% endif %}
