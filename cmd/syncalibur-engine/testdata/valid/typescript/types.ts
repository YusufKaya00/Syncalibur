import React from "react";
type Path<T> = T extends `${infer A}/${infer B}` ? [A, ...Path<B>] : [T];
@Injectable()
export class Api<T extends { id: string }> {
  private readonly re = /["'(]/;
  constructor(private http: Http) {}
  get(id: number): Promise<T | undefined> {
    const url = `${this.base}/${encodeURIComponent(`it's ${id}`)}`; // it's (
    return a < b && c > d ? this.http.get<T>(url)! : undefined;
  }
}
declare module "*.svg";
