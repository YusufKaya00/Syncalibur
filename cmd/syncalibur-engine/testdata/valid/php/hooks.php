<?php
class User
{
    public string $name {
        get => ucfirst($this->name);
        set(string $value) {
            $this->name = trim($value);
        }
    }

    public private(set) int $age = 0;
}

echo new User()->name;
